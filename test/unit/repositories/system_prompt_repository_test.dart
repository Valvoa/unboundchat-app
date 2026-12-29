// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart'
    show TableUpdateQuery, Value, BooleanExpressionOperators;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/system_prompt_sync_identity.dart';
import 'package:unboundchat/features/settings/data/repositories/system_prompt_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/services/agent/runtime/identity/persona_migration.dart';

import '../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late SystemPromptRepository repo;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = createTestDatabase();
    repo = SystemPromptRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  test(
    'deleting default after retirement selects the first visible persona',
    () async {
      await PersonaToIdentityMigration(db, _NoWorkspaceFiles()).run();
      await repo.createPrompt(name: 'Visible first', content: 'Body');
      await repo.createPrompt(name: 'Visible second', content: 'Body');
      final doomed = await repo.createPrompt(name: 'Default', content: 'Body');
      await repo.setDefaultPrompt(doomed.id);
      final candidates =
          (await repo.getAllPrompts()).where((p) => p.id != doomed.id).toList()
            ..sort((a, b) => a.id.compareTo(b.id));
      final visible = candidates.first;
      final hidden = await (db.select(
        db.systemPrompts,
      )..where((p) => p.hiddenAt.isNotNull())).get();
      expect(hidden, isNotEmpty);
      expect(await repo.deletePrompt(doomed.id), isTrue);
      expect((await repo.getDefaultPrompt())?.id, visible.id);
      final defaults =
          await (db.select(db.systemPrompts)..where(
                (p) => p.isDefault.equals(true) & p.isDeleted.equals(false),
              ))
              .get();
      expect(defaults.map((p) => p.id), [visible.id]);
      for (final row in hidden) {
        expect((await repo.getPromptById(row.id))?.hiddenAt, row.hiddenAt);
      }
    },
  );

  group('sync document v2', () {
    late AppDatabase otherDb;
    late SystemPromptRepository other;
    setUp(() async {
      otherDb = createTestDatabase();
      other = SystemPromptRepository(otherDb);
      // Both devices exist before user edits; seed clocks must not decide
      // whether a later user action wins.
      await repo.getAllPrompts();
      await other.getAllPrompts();
    });
    tearDown(() => otherDb.close());

    Future<Map<String, dynamic>> document(SystemPromptRepository r) async =>
        await r.exportPromptsDocument();
    Future<void> receive(
      SystemPromptRepository r,
      Map<String, dynamic> d,
    ) async {
      await r.importPromptsDocument(d);
    }

    Map<String, dynamic> live(
      String name,
      String time, {
      String? id,
      int revision = 0,
      String content = 'Body',
    }) => {
      'name': name,
      'content': content,
      'updatedAt': time,
      'syncId': ?id,
      'revision': revision,
    };
    Future<void> seedDead({String? name}) => receive(other, {
      'v': 2,
      'prompts': <dynamic>[],
      'tombstones': [
        {
          'syncId': 'dead',
          'name': ?name,
          'updatedAt': '2030-01-01T00:00:00Z',
          'revision': 4,
        },
      ],
    });

    test('stable ids never merge by name, even within one import', () async {
      final local = await other.createPrompt(name: 'Same', content: 'Local');
      await receive(other, {
        'v': 2,
        'prompts': [
          live('Same', '2030-01-01T00:00:00Z', id: 'a'),
          live('Same', '2030-01-01T00:00:00Z', id: 'b'),
        ],
      });
      expect((await other.getCustomPrompts()).map((p) => p.syncId).toSet(), {
        local.syncId,
        'a',
        'b',
      });
    });

    test('legacy inserts are consumed within the same import', () async {
      await receive(other, {
        'prompts': [
          live('Same', '2030-01-01T00:00:00Z'),
          live('Same', '2030-01-01T00:00:00Z'),
          live('Same', '2030-01-01T00:00:00Z'),
        ],
      });
      final rows = await other.getCustomPrompts();
      expect(rows, hasLength(3));
      expect(rows.map((p) => p.syncId).toSet(), hasLength(3));
    });

    test(
      'legacy minted identity stays pending until sent to the server',
      () async {
        await receive(other, {
          'prompts': [live('Legacy', '2030-01-01T00:00:00Z')],
        });
        final row = (await other.getCustomPrompts()).single;
        expect(row.syncId, isNotNull);
        expect(row.pendingSync, isTrue);
      },
    );

    test('legacy name candidates are chosen by stable id', () async {
      for (final target in [repo, other]) {
        await receive(target, {
          'v': 2,
          'prompts': [
            live('First', '2020-01-01T00:00:00Z', id: 'z'),
            live('Second', '2020-01-01T00:00:00Z', id: 'a'),
          ],
        });
      }
      for (final database in [db, otherDb]) {
        await (database.update(database.systemPrompts)
              ..where((p) => p.isBuiltIn.equals(false)))
            .write(const SystemPromptsCompanion(name: Value('Same')));
      }
      for (final target in [repo, other]) {
        await receive(target, {
          'prompts': [live('Same', '2030-01-01T00:00:00Z', content: 'Chosen')],
        });
        expect(
          (await target.getCustomPrompts())
              .singleWhere((p) => p.content == 'Chosen')
              .syncId,
          'a',
        );
      }
    });

    test(
      'fresh built-in seed loses to an older user edit and is not exported',
      () async {
        final a = (await repo.getBuiltInPrompts()).first;
        final b = (await other.getBuiltInPrompts()).singleWhere(
          (p) => p.builtInKey == a.builtInKey,
        );
        // Model the deterministic seed ids from the prerequisite follow-up.
        for (final (database, row, time) in [
          (db, a, DateTime.utc(2020)),
          (otherDb, b, DateTime.utc(2030)),
        ]) {
          await (database.update(
            database.systemPrompts,
          )..where((p) => p.id.equals(row.id))).write(
            SystemPromptsCompanion(
              syncId: const Value('built-in-shared'),
              updatedAt: Value(time),
            ),
          );
        }
        await repo.updatePrompt(id: a.id, content: 'User edit');
        final remote = await document(repo);
        await receive(other, remote);
        expect((await other.getPromptById(b.id))!.content, 'User edit');
        expect((await other.getPromptById(b.id))!.pendingSync, isFalse);
        expect(
          (await document(other))['builtInStates'],
          remote['builtInStates'],
        );
        await receive(repo, await document(other));
        expect((await repo.getPromptById(a.id))!.content, 'User edit');
      },
    );

    test('named tombstone does not suppress unrelated legacy entry', () async {
      await seedDead(name: 'Gone');
      await receive(other, {
        'prompts': [live('Different', '2020-01-01T00:00:00Z')],
      });
      expect((await other.getCustomPrompts()).single.name, 'Different');
    });
    test('newer legacy same-name entry is a new identity', () async {
      await seedDead(name: 'Gone');
      await receive(other, {
        'prompts': [live('Gone', '2031-01-01T00:00:00Z')],
      });
      final row = (await other.getCustomPrompts()).single;
      expect(row.syncId, isNot('dead'));
      expect(row.syncId, hasLength(36));
    });
    test('nameless tombstone cannot suppress legacy entry', () async {
      await seedDead();
      await receive(other, {
        'prompts': [live('Gone', '2020-01-01T00:00:00Z')],
      });
      expect(await other.getCustomPrompts(), hasLength(1));
    });
    test('pre-rename legacy copy reappears once then stays deleted', () async {
      await seedDead(name: 'After');
      final old = {
        'prompts': [live('Before', '2020-01-01T00:00:00Z')],
      };
      await receive(other, old);
      await other.deletePrompt((await other.getCustomPrompts()).single.id);
      await receive(other, old);
      expect(await other.getCustomPrompts(), isEmpty);
    });
    test(
      'missing or invalid legacy time is suppressed only by exact name',
      () async {
        await seedDead(name: 'Gone');
        await receive(other, {
          'prompts': [
            {'name': 'Gone', 'content': 'Body'},
            live('Gone', 'invalid'),
            live('gone', 'invalid'),
          ],
        });
        expect((await other.getCustomPrompts()).single.name, 'gone');
      },
    );
    test(
      'live stable name claim takes priority over legacy tombstone',
      () async {
        await seedDead(name: 'Gone');
        final row = await other.createPrompt(name: 'Gone', content: 'Local');
        // Pin the local edit time so the result never depends on today.
        await (otherDb.update(
          otherDb.systemPrompts,
        )..where((p) => p.id.equals(row.id))).write(
          SystemPromptsCompanion(updatedAt: Value(DateTime.utc(2025))),
        );
        await receive(other, {
          'prompts': [live('Gone', '2031-01-01T00:00:00Z')],
        });
        final result = (await other.getCustomPrompts()).single;
        expect(result.syncId, row.syncId);
        expect(result.content, 'Body');
      },
    );
    test('legacy adopts ids and consumes duplicate-name matches', () async {
      final local = await other.createPrompt(name: 'Same', content: 'Local');
      await receive(other, {
        'prompts': [
          live('Same', '2030-01-01T00:00:00Z'),
          live('Same', '2030-01-01T00:00:00Z'),
        ],
      });
      final rows = await other.getCustomPrompts();
      expect(rows, hasLength(2));
      expect(rows.map((p) => p.syncId), contains(local.syncId));
      expect(rows.map((p) => p.syncId).toSet(), hasLength(2));
    });
    test('legacy in v2 out remains readable as a legacy document', () async {
      await receive(repo, {
        'prompts': [live('Legacy', '2030-01-01T00:00:00Z')],
      });
      final d = await document(repo);
      await receive(other, {'prompts': d['prompts']});
      expect((await other.getCustomPrompts()).single.content, 'Body');
    });
    test('built-in default travels and clears the former default', () async {
      final builtIn = (await repo.getBuiltInPrompts()).last;
      await repo.setDefaultPrompt(builtIn.id);
      await receive(other, await document(repo));
      expect((await other.getDefaultPrompt())!.builtInKey, builtIn.builtInKey);
      expect(
        (await other.getAllPrompts()).where((p) => p.isDefault),
        hasLength(1),
      );
    });
    test('unknown built-in keys are ignored', () async {
      await receive(other, {
        'v': 2,
        'prompts': <dynamic>[],
        'builtInStates': [
          {
            ...live('Unknown', '2030-01-01T00:00:00Z', id: 'unknown'),
            'builtInKey': 'future-key',
          },
        ],
      });
      expect(await other.getCustomPrompts(), isEmpty);
      expect(
        (await other.getAllPrompts()).any((p) => p.syncId == 'unknown'),
        isFalse,
      );
    });
    test('equal time tombstone beats live in both directions', () async {
      final entry = live(
        'Same',
        '2030-01-01T00:00:00Z',
        id: 'same',
        revision: 3,
      );
      final alive = {
        'v': 2,
        'prompts': [entry],
      };
      final dead = {
        'v': 2,
        'prompts': <dynamic>[],
        'tombstones': [entry],
      };
      await receive(repo, alive);
      await receive(other, dead);
      final a = await document(repo);
      final b = await document(other);
      await receive(repo, b);
      await receive(other, a);
      expect(await repo.getCustomPrompts(), isEmpty);
      expect(await other.getCustomPrompts(), isEmpty);
    });
    test('different stable identities survive in both directions', () async {
      for (final higherRevision in [false, true]) {
        await db.delete(db.systemPrompts).go();
        await otherDb.delete(otherDb.systemPrompts).go();
        await receive(repo, {
          'v': 2,
          'prompts': [
            live(
              'Same',
              '2030-01-01T00:00:00Z',
              id: 'a',
              revision: higherRevision ? 5 : 3,
              content: 'A',
            ),
          ],
        });
        await receive(other, {
          'v': 2,
          'prompts': [
            live(
              'Same',
              '2030-01-01T00:00:00Z',
              id: 'z',
              revision: 3,
              content: 'Z',
            ),
          ],
        });
        final a = await document(repo);
        final b = await document(other);
        await receive(repo, b);
        await receive(other, a);
        final left = await document(repo);
        final right = await document(other);
        expect(left['prompts'], hasLength(2));
        expect(left['prompts'], right['prompts']);
      }
    });
    test('newer live state revives a known tombstone', () async {
      await seedDead(name: 'Gone');
      await receive(other, {
        'v': 2,
        'prompts': [
          live('Gone', '2031-01-01T00:00:00Z', id: 'dead', revision: 5),
        ],
      });
      expect((await other.getCustomPrompts()).single.syncId, 'dead');
    });

    test(
      'same identity equal-clock edits converge independent of arrival',
      () async {
        for (final pair in [(repo, 'Alpha'), (other, 'Zulu')]) {
          await receive(pair.$1, {
            'v': 2,
            'prompts': [
              live(
                'Same',
                '2030-01-01T00:00:00Z',
                id: 'same',
                revision: 3,
                content: pair.$2,
              ),
            ],
          });
        }
        final a = await document(repo);
        final b = await document(other);
        await receive(repo, b);
        await receive(other, a);
        expect(
          (await document(repo))['prompts'],
          (await document(other))['prompts'],
        );
        final converged = await document(repo);
        await receive(repo, a);
        await receive(other, b);
        expect((await document(repo))['prompts'], converged['prompts']);
        expect((await document(other))['prompts'], converged['prompts']);
      },
    );

    for (final variation in <String, List<Object?>>{
      'name': ['Alpha', 'Zulu'],
      'icon': [null, 'star'],
      'isDefault': [false, true],
      'defaultModelKey': [null, 'provider/model'],
      'createdAt': ['2029-01-01T00:00:00Z', '2029-02-01T00:00:00Z'],
    }.entries) {
      test(
        'equal-clock ${variation.key} edits converge and stay stable',
        () async {
          for (final pair in [(repo, 0), (other, 1)]) {
            await receive(pair.$1, {
              'v': 2,
              'prompts': [
                {
                  ...live(
                    'Same',
                    '2030-01-01T00:00:00Z',
                    id: 'same',
                    revision: 3,
                  ),
                  variation.key: variation.value[pair.$2],
                },
              ],
            });
          }
          final a = await document(repo);
          final b = await document(other);
          await receive(repo, b);
          await receive(other, a);
          final converged = (await document(repo))['prompts'];
          expect((await document(other))['prompts'], converged);
          await receive(repo, a);
          await receive(other, b);
          expect((await document(repo))['prompts'], converged);
          expect((await document(other))['prompts'], converged);
        },
      );
    }

    test('equal-clock tombstone names converge and stay deleted', () async {
      for (final pair in [(repo, 'Alpha'), (other, 'Zulu')]) {
        await receive(pair.$1, {
          'v': 2,
          'prompts': <dynamic>[],
          'tombstones': [
            live(pair.$2, '2030-01-01T00:00:00Z', id: 'same', revision: 3),
          ],
        });
      }
      final a = await document(repo);
      final b = await document(other);
      await receive(repo, b);
      await receive(other, a);
      final converged = (await document(repo))['tombstones'];
      expect((await document(other))['tombstones'], converged);
      await receive(repo, a);
      await receive(other, b);
      expect((await document(repo))['tombstones'], converged);
      expect((await document(other))['tombstones'], converged);
      expect(await repo.getCustomPrompts(), isEmpty);
      expect(await other.getCustomPrompts(), isEmpty);
    });

    test(
      'fractional wire timestamps cannot defeat persisted tie ordering',
      () async {
        final a = {
          'v': 2,
          'prompts': [
            live(
              'Same',
              '2030-01-01T00:00:00.123Z',
              id: 'same',
              revision: 3,
              content: 'Alpha',
            ),
          ],
        };
        final b = {
          'v': 2,
          'prompts': [
            live(
              'Same',
              '2030-01-01T00:00:00.987Z',
              id: 'same',
              revision: 3,
              content: 'Zulu',
            ),
          ],
        };
        await receive(repo, a);
        await receive(other, b);
        await receive(repo, b);
        await receive(other, a);
        final converged = (await document(repo))['prompts'];
        expect((await document(other))['prompts'], converged);
        for (var round = 0; round < 3; round++) {
          await receive(repo, a);
          await receive(other, b);
          expect((await document(repo))['prompts'], converged);
          expect((await document(other))['prompts'], converged);
        }
      },
    );

    test('same identity uses revision on equal timestamps', () async {
      await receive(repo, {
        'v': 2,
        'prompts': [
          live(
            'Same',
            '2030-01-01T00:00:00Z',
            id: 'same',
            revision: 1,
            content: 'Old',
          ),
        ],
      });
      await receive(other, {
        'v': 2,
        'prompts': [
          live(
            'Same',
            '2030-01-01T00:00:00Z',
            id: 'same',
            revision: 2,
            content: 'New',
          ),
        ],
      });
      final a = await document(repo);
      final b = await document(other);
      await receive(repo, b);
      await receive(other, a);
      for (final r in [repo, other]) {
        final row = (await r.getCustomPrompts()).single;
        expect(row.content, 'New');
        expect(row.localRevision, 2);
        // The side retaining its newer state still owes that state to the server.
        expect(row.pendingSync, identical(r, other));
      }
    });
    test('default claims resolve once by revision then id', () async {
      for (final r in [repo, other]) {
        await receive(r, {
          'v': 2,
          'prompts': [
            {
              ...live('A', '2030-01-01T00:00:00Z', id: 'a', revision: 2),
              'isDefault': true,
            },
            {
              ...live('B', '2030-01-01T00:00:00Z', id: 'z', revision: 2),
              'isDefault': true,
            },
            {
              ...live('C', '2030-01-01T00:00:00Z', id: 'zz', revision: 1),
              'isDefault': true,
            },
          ],
        });
        expect((await r.getDefaultPrompt())!.syncId, 'z');
        expect(
          (await r.getAllPrompts()).where((p) => p.isDefault),
          hasLength(1),
        );
      }
    });
    test('empty document never deletes by omission', () async {
      final row = await repo.createPrompt(name: 'Keep', content: 'Body');
      await receive(repo, {
        'v': 2,
        'prompts': <dynamic>[],
        'tombstones': <dynamic>[],
      });
      expect((await repo.getCustomPrompts()).single.syncId, row.syncId);
    });
    test('document arrays have stable id order', () async {
      await receive(repo, {
        'v': 2,
        'prompts': [
          live('Z', '2030-01-01T00:00:00Z', id: 'z'),
          live('A', '2030-01-01T00:00:00Z', id: 'a'),
        ],
        'tombstones': [
          {...live('Y', '2030-01-01T00:00:00Z', id: 'y')},
          {...live('B', '2030-01-01T00:00:00Z', id: 'b')},
        ],
      });
      final d = await document(repo);
      expect((d['prompts'] as List).map((p) => p['syncId']), ['a', 'z']);
      expect((d['tombstones'] as List).map((p) => p['syncId']), ['b', 'y']);
      expect(await document(repo), d);
    });
    test('malformed entries are skipped and the rest still merges', () async {
      await receive(repo, {
        'v': 2,
        'prompts': [
          live('Valid', '2030-01-01T00:00:00Z', id: 'valid'),
          live('No identity', '2030-01-01T00:00:00Z'),
          {...live('Bad name', '2030-01-01T00:00:00Z', id: 'n'), 'name': 7},
          {...live('Bad rev', '2030-01-01T00:00:00Z', id: 'r'), 'revision': ''},
          'not an entry',
        ],
        'tombstones': 'not a list',
        'builtInStates': [null],
      });
      expect((await repo.getCustomPrompts()).map((p) => p.syncId), ['valid']);
    });

    // Every sync cycle once re-pulled the unchanged personas document and
    // logged an `update` import per prompt. Each one rewrote an identical row
    // and woke every prompt watcher for nothing.
    test('re-importing an unchanged document writes nothing', () async {
      final coach = await repo.createPrompt(name: 'Coach', content: 'Be kind');
      await repo.createPrompt(name: 'Editor', content: 'Be terse');
      await repo.setDefaultPrompt(coach.id);
      final builtIn = (await repo.getAllPrompts()).firstWhere(
        (p) => p.isBuiltIn,
      );
      await repo.updatePrompt(id: builtIn.id, content: 'Edited built-in');
      final cloud = await document(repo);
      await receive(other, cloud);
      final settled = await document(other);

      final writes = <Object>[];
      final subscription = otherDb
          .tableUpdates(TableUpdateQuery.onTable(otherDb.systemPrompts))
          .listen(writes.add);
      addTearDown(subscription.cancel);
      for (var cycle = 0; cycle < 3; cycle++) {
        await receive(other, cloud);
      }
      await pumpEventQueue();

      expect(writes, isEmpty);
      expect(await document(other), settled);
    });

    test('a newer document version is skipped without any write', () async {
      final before = await document(repo);
      final future = {
        'v': 3,
        'prompts': [live('Future', '2030-01-01T00:00:00Z', id: 'future')],
      };
      await receive(repo, future);
      expect(await document(repo), before);
      expect(isSupportedPromptsDocument(future), isFalse);
      expect(isSupportedPromptsDocument({'v': '2'}), isFalse);
      expect(isSupportedPromptsDocument({'v': 2}), isTrue);
      expect(isSupportedPromptsDocument(<String, dynamic>{}), isTrue);
    });

    test('canonical hashing tolerates a malformed cloud document', () {
      final canonical = canonicalizePromptsDocument({
        'v': 2,
        'prompts': ['junk', live('Kept', '2030-01-01T00:00:00Z', id: 'kept')],
        'tombstones': 5,
      });
      expect((canonical['prompts'] as List).single['syncId'], 'kept');
      expect(canonical['tombstones'], isEmpty);
    });

    test('export gives an unidentified built-in its derived id', () async {
      final builtIns = await repo.getBuiltInPrompts();
      final first = builtIns.first;
      final second = builtIns.last;
      await (db.update(db.systemPrompts)
            ..where((p) => p.id.isIn([first.id, second.id])))
          .write(const SystemPromptsCompanion(syncId: Value(null)));
      // The derived id of the second key is already held by another row, so
      // that one must fall back to a fresh id instead of colliding.
      final squatter = await repo.createPrompt(name: 'Squat', content: 'x');
      await (db.update(
        db.systemPrompts,
      )..where((p) => p.id.equals(squatter.id))).write(
        SystemPromptsCompanion(
          syncId: Value(builtInSystemPromptSyncId(second.builtInKey!)),
        ),
      );
      await document(repo);
      final firstId = (await repo.getPromptById(first.id))!.syncId;
      final secondId = (await repo.getPromptById(second.id))!.syncId;
      expect(firstId, builtInSystemPromptSyncId(first.builtInKey!));
      expect(secondId, hasLength(36));
      expect(secondId, isNot(builtInSystemPromptSyncId(second.builtInKey!)));
    });

    test('rename converges without duplicate', () async {
      final a = await repo.createPrompt(name: 'Before', content: 'Body');
      await receive(other, await document(repo));
      await repo.updatePrompt(id: a.id, name: 'After');
      await receive(other, await document(repo));
      final rows = await other.getCustomPrompts();
      expect(rows, hasLength(1));
      expect(rows.single.name, 'After');
      expect(rows.single.syncId, a.syncId);
    });

    test('unknown named tombstone blocks an older legacy copy', () async {
      await receive(other, {
        'v': 2,
        'prompts': <dynamic>[],
        'tombstones': [
          {
            'syncId': 'dead',
            'name': 'Gone',
            'updatedAt': '2030-01-01T00:00:00Z',
            'revision': 4,
          },
        ],
      });
      await receive(other, {
        'prompts': [
          {
            'name': 'Gone',
            'content': 'Old',
            'updatedAt': '2020-01-01T00:00:00Z',
          },
        ],
      });
      expect(await other.getCustomPrompts(), isEmpty);
      final dead = (await otherDb.select(otherDb.systemPrompts).get())
          .singleWhere((p) => p.syncId == 'dead');
      expect(dead.isDeleted, isTrue);
    });

    test('old readers see only live entries with legacy keys', () async {
      await repo.createPrompt(name: 'Keep', content: 'Body');
      final gone = await repo.createPrompt(name: 'Gone', content: 'Body');
      await repo.deletePrompt(gone.id);
      final d = await document(repo);
      final live = (d['prompts'] as List).cast<Map<String, dynamic>>();
      expect(live, hasLength(1));
      expect(
        live.single.keys,
        containsAll(['name', 'content', 'isDefault', 'createdAt', 'updatedAt']),
      );
      expect(live.single.containsKey('isDeleted'), isFalse);
      expect(live.single.containsKey('deleted'), isFalse);
      expect(live.single['name'], 'Keep');
      // An unversioned document is how pre-v2 writers shaped this data.
      await receive(other, {'prompts': live});
      expect((await other.getCustomPrompts()).single.name, 'Keep');
    });

    test('delete last custom travels and stays deleted on return', () async {
      final a = await repo.createPrompt(name: 'Only', content: 'Body');
      await receive(other, await document(repo));
      await repo.deletePrompt(a.id);
      final d = await document(repo);
      expect(d['prompts'], isEmpty);
      expect(d['tombstones'], hasLength(1));
      await receive(other, d);
      expect(await other.getCustomPrompts(), isEmpty);
      await receive(repo, await document(other));
      expect(await repo.getCustomPrompts(), isEmpty);
    });

    for (final hidden in [false, true]) {
      for (final version in [null, 1]) {
        test('S1 .24 legacy $version does not revive a retired built-in '
            'or hide a same-name custom prompt (hidden: $hidden)', () async {
          if (hidden) {
            await PersonaToIdentityMigration(db, _NoWorkspaceFiles()).run();
          }
          final retired = await (db.select(
            db.systemPrompts,
          )..where((p) => p.builtInKey.equals('researcher'))).getSingle();
          final custom = await repo.createPrompt(
            name: retired.name,
            content: 'My own research rules',
          );
          await receive(repo, {
            'v': ?version,
            'prompts': [
              {'name': retired.name, 'content': retired.content},
            ],
          });
          final customs = await repo.getCustomPrompts();
          expect(customs, hasLength(1));
          expect(customs.single.id, custom.id);
          expect(customs.single.content, 'My own research rules');
          if (hidden) {
            await PersonaToIdentityMigration(
              otherDb,
              _NoWorkspaceFiles(),
            ).run();
          }
          await receive(other, {
            'v': ?version,
            'prompts': [
              {'name': retired.name, 'content': retired.content},
            ],
          });
          expect(await other.getCustomPrompts(), isEmpty);
          await receive(other, {
            'v': ?version,
            'prompts': [
              {
                'name': retired.name,
                'content': 'A real custom prompt with the retired name',
              },
            ],
          });
          expect(
            (await other.getCustomPrompts()).single.content,
            'A real custom prompt with the retired name',
          );
          await receive(repo, {
            'v': ?version,
            'prompts': [
              {
                'name': retired.name,
                'content': 'User content from another device',
                'updatedAt': '2030-01-01T00:00:00Z',
              },
            ],
          });
          expect(
            (await repo.getCustomPrompts()).single.content,
            'User content from another device',
          );
          final stillHidden = await (db.select(
            db.systemPrompts,
          )..where((p) => p.id.equals(retired.id))).getSingle();
          expect(stillHidden.hiddenAt, retired.hiddenAt);
        });
      }
    }

    test('a newer edit from an older client keeps a retired persona '
        'hidden', () async {
      // personas_to_identity_v1 hid the workflow personas on this device.
      await PersonaToIdentityMigration(db, _NoWorkspaceFiles()).run();
      Future<SystemPrompt> researcher() => (db.select(
        db.systemPrompts,
      )..where((p) => p.builtInKey.equals('researcher'))).getSingle();
      final hidden = await researcher();
      expect(hidden.hiddenAt, isNotNull);

      // An older client knows nothing of hiddenAt and edited it later.
      await receive(repo, {
        'v': 2,
        'prompts': <dynamic>[],
        'builtInStates': [
          {
            'syncId': builtInSystemPromptSyncId('researcher'),
            'builtInKey': 'researcher',
            'name': 'Researcher',
            'content': 'Edited on an older client',
            'isDefault': false,
            'createdAt': '2026-01-01T00:00:00Z',
            'updatedAt': '2030-01-01T00:00:00Z',
            'revision': hidden.localRevision + 5,
          },
        ],
      });

      final merged = await researcher();
      expect(merged.content, 'Edited on an older client');
      expect(merged.hiddenAt, hidden.hiddenAt);
      expect(
        (await repo.getAllPrompts()).map((p) => p.builtInKey),
        isNot(contains('researcher')),
      );
    });
    test('a pulled default on a hidden retired persona does not displace '
        'the visible default', () async {
      await PersonaToIdentityMigration(db, _NoWorkspaceFiles()).run();
      final coder = await (db.select(
        db.systemPrompts,
      )..where((p) => p.builtInKey.equals('coder'))).getSingle();
      expect(coder.hiddenAt, isNotNull);
      final mine = await repo.createPrompt(
        name: 'Mine',
        content: 'Body',
        isDefault: true,
      );

      // An older client, which never hides personas, made Coder its default.
      await receive(repo, {
        'v': 2,
        'prompts': <dynamic>[],
        'builtInStates': [
          {
            'syncId': builtInSystemPromptSyncId('coder'),
            'builtInKey': 'coder',
            'name': coder.name,
            'content': coder.content,
            'icon': coder.icon,
            'isDefault': true,
            'createdAt': '2026-01-01T00:00:00Z',
            'updatedAt': '2030-01-01T00:00:00Z',
            'revision': coder.localRevision + 5,
          },
        ],
      });

      expect((await repo.getDefaultPrompt())?.id, mine.id);
      final merged = await (db.select(
        db.systemPrompts,
      )..where((p) => p.id.equals(coder.id))).getSingle();
      expect(merged.isDefault, isFalse);
      expect(merged.pendingSync, isTrue);
      expect(merged.hiddenAt, coder.hiddenAt);
    });

    test('one pulled document that clears the visible default and makes a '
        'hidden persona default leaves None, not a hidden default', () async {
      await PersonaToIdentityMigration(db, _NoWorkspaceFiles()).run();
      final coder = await (db.select(
        db.systemPrompts,
      )..where((p) => p.builtInKey.equals('coder'))).getSingle();
      final mine = await repo.createPrompt(
        name: 'Mine',
        content: 'Body',
        isDefault: true,
      );
      final sent = (await document(repo))['prompts'] as List;
      final mineState = Map<String, dynamic>.from(
        sent.cast<Map<String, dynamic>>().singleWhere(
          (entry) => entry['syncId'] == mine.syncId,
        ),
      );

      // An older client, which never hides personas, moved its default from
      // Mine to Coder in one change.
      await receive(repo, {
        'v': 2,
        'prompts': [
          {
            ...mineState,
            'isDefault': false,
            'updatedAt': '2030-01-01T00:00:00Z',
            'revision': mine.localRevision + 5,
          },
        ],
        'builtInStates': [
          {
            'syncId': builtInSystemPromptSyncId('coder'),
            'builtInKey': 'coder',
            'name': coder.name,
            'content': coder.content,
            'icon': coder.icon,
            'isDefault': true,
            'createdAt': '2026-01-01T00:00:00Z',
            'updatedAt': '2030-01-01T00:00:00Z',
            'revision': coder.localRevision + 5,
          },
        ],
      });

      final mineAfter = await repo.getPromptById(mine.id);
      expect(mineAfter?.isDefault, isFalse);
      expect(await repo.getDefaultPrompt(), isNull);
      expect(
        await (db.select(
          db.systemPrompts,
        )..where((p) => p.isDefault.equals(true))).get(),
        isEmpty,
      );
    });
  });

  group('SystemPromptRepository', () {
    test('delete retains a hidden tombstone with sync metadata', () async {
      final prompt = await repo.createPrompt(name: 'Deleted', content: 'Body');
      expect(await repo.deletePrompt(prompt.id), isTrue);
      final rows = await db
          .customSelect(
            'SELECT is_deleted, pending_sync, local_revision FROM system_prompts '
            'WHERE id = ${prompt.id}',
          )
          .get();
      expect(rows, hasLength(1));
      expect(rows.single.read<int>('is_deleted'), 1);
      expect(rows.single.read<int>('pending_sync'), 1);
      expect(rows.single.read<int>('local_revision'), prompt.localRevision + 1);
      expect(
        (await repo.getAllPrompts()).map((p) => p.id),
        isNot(contains(prompt.id)),
      );
      expect(await repo.getCustomPrompts(), isEmpty);
      expect(
        (await repo.watchAllPrompts().first).map((p) => p.id),
        isNot(contains(prompt.id)),
      );
      expect(await repo.getPromptById(prompt.id), isNull);
      expect((await repo.exportPromptsDocument())['prompts'], isEmpty);
      expect(await repo.deletePrompt(prompt.id), isFalse);
    });

    test(
      'built-in default change marks both rows and calls back once',
      () async {
        final builtIns = await repo.getBuiltInPrompts();
        await repo.setDefaultPrompt(builtIns.first.id);
        final old = DateTime.utc(2000);
        await db
            .update(db.systemPrompts)
            .write(
              SystemPromptsCompanion(
                updatedAt: Value(old),
                localRevision: const Value(7),
                pendingSync: const Value(false),
              ),
            );
        var callbacks = 0;
        repo.onPromptsChanged = () => callbacks++;
        await repo.setDefaultPrompt(builtIns.last.id);
        final previous = (await repo.getPromptById(builtIns.first.id))!;
        final next = (await repo.getPromptById(builtIns.last.id))!;
        expect(previous.isDefault, isFalse);
        expect(next.isDefault, isTrue);
        expect(
          [
            previous.updatedAt.isAfter(old),
            next.updatedAt.isAfter(old),
            callbacks,
          ],
          [true, true, 1],
        );
        for (final prompt in [previous, next]) {
          expect(prompt.localRevision, 8);
          expect(prompt.pendingSync, isTrue);
        }
        expect(await repo.getLastSyncedAt(), isNotNull);
      },
    );

    test(
      'new personas have distinct stable identities and pending sync',
      () async {
        final first = await repo.createPrompt(
          name: 'First id',
          content: 'Body',
        );
        final second = await repo.createPrompt(
          name: 'Second id',
          content: 'Body',
        );
        expect(first.syncId, hasLength(36));
        expect(second.syncId, hasLength(36));
        expect(first.syncId, isNot(second.syncId));
        expect(first.pendingSync, isTrue);
        expect(second.pendingSync, isTrue);
      },
    );

    test(
      'default deletion promotes only a live row with new metadata',
      () async {
        await repo.getAllPrompts();
        await db.delete(db.systemPrompts).go();
        final deleted = await repo.createPrompt(name: 'Old', content: 'Body');
        await repo.deletePrompt(deleted.id);
        final live = await repo.createPrompt(name: 'Live', content: 'Body');
        final current = await repo.createPrompt(
          name: 'Current',
          content: 'Body',
          isDefault: true,
        );
        final old = DateTime.utc(2000);
        await db
            .update(db.systemPrompts)
            .write(
              SystemPromptsCompanion(
                updatedAt: Value(old),
                localRevision: const Value(7),
                pendingSync: const Value(false),
              ),
            );
        final conversationId = await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'Chat',
                systemPromptId: Value(current.id),
              ),
            );
        var callbacks = 0;
        repo.onPromptsChanged = () => callbacks++;
        await repo.deletePrompt(current.id);
        final promoted = (await repo.getDefaultPrompt())!;
        expect(promoted.id, live.id);
        expect(promoted.isDeleted, isFalse);
        expect(promoted.updatedAt.isAfter(old), isTrue);
        expect(promoted.localRevision, 8);
        expect(promoted.pendingSync, isTrue);
        expect(callbacks, 1);
        expect(
          (await (db.select(
                db.conversations,
              )..where((c) => c.id.equals(conversationId))).getSingle())
              .systemPromptId,
          isNull,
        );
      },
    );

    test('deleting the last live default leaves an empty export', () async {
      await repo.getAllPrompts();
      await db.delete(db.systemPrompts).go();
      final only = await repo.createPrompt(
        name: 'Only',
        content: 'Body',
        isDefault: true,
      );
      expect(await repo.deletePrompt(only.id), isTrue);
      expect(await repo.getDefaultPrompt(), isNull);
      expect(await repo.getCustomPrompts(), isEmpty);
      expect((await repo.exportPromptsDocument())['prompts'], isEmpty);
    });

    test('clear default marks the row and calls back once', () async {
      final prompt = (await repo.getBuiltInPrompts()).first;
      await repo.setDefaultPrompt(prompt.id);
      final old = DateTime.utc(2000);
      await db
          .update(db.systemPrompts)
          .write(
            SystemPromptsCompanion(
              updatedAt: Value(old),
              localRevision: const Value(4),
              pendingSync: const Value(false),
            ),
          );
      var callbacks = 0;
      repo.onPromptsChanged = () => callbacks++;
      await repo.clearDefaultPrompt();
      final cleared = (await repo.getPromptById(prompt.id))!;
      expect(cleared.isDefault, isFalse);
      expect(cleared.updatedAt.isAfter(old), isTrue);
      expect(cleared.localRevision, 5);
      expect(cleared.pendingSync, isTrue);
      expect(callbacks, 1);
      expect(await repo.getLastSyncedAt(), isNotNull);
    });

    test(
      'update and reset each advance revision and preserve identity',
      () async {
        final prompt = (await repo.getBuiltInPrompts()).first;
        await (db.update(db.systemPrompts)
              ..where((p) => p.id.equals(prompt.id)))
            .write(const SystemPromptsCompanion(pendingSync: Value(false)));
        var callbacks = 0;
        repo.onPromptsChanged = () => callbacks++;
        final updated = await repo.updatePrompt(
          id: prompt.id,
          content: 'Changed',
          isDefault: true,
        );
        expect(updated.localRevision, prompt.localRevision + 1);
        expect(updated.pendingSync, isTrue);
        expect(updated.syncId, prompt.syncId);
        expect(callbacks, 1);
        await (db.update(db.systemPrompts)
              ..where((p) => p.id.equals(prompt.id)))
            .write(const SystemPromptsCompanion(pendingSync: Value(false)));
        final reset = (await repo.resetBuiltInPrompt(prompt.id))!;
        expect(reset.content, prompt.content);
        expect(reset.localRevision, updated.localRevision + 1);
        expect(reset.pendingSync, isTrue);
        expect(reset.syncId, prompt.syncId);
        expect(callbacks, 2);
      },
    );

    test(
      'corrupt deleted built-in defaults are hidden from every reader',
      () async {
        final prompt = (await repo.getBuiltInPrompts()).first;
        await repo.clearDefaultPrompt();
        await (db.update(
          db.systemPrompts,
        )..where((p) => p.id.equals(prompt.id))).write(
          const SystemPromptsCompanion(
            isDeleted: Value(true),
            isDefault: Value(true),
          ),
        );
        expect(await repo.getDefaultPrompt(), isNull);
        expect(await repo.getPromptById(prompt.id), isNull);
        expect(
          (await repo.getBuiltInPrompts()).map((p) => p.id),
          isNot(contains(prompt.id)),
        );
        expect(
          (await repo.getAllPrompts()).map((p) => p.id),
          isNot(contains(prompt.id)),
        );
        expect(
          (await repo.watchAllPrompts().first).map((p) => p.id),
          isNot(contains(prompt.id)),
        );
      },
    );

    group('getAllPrompts', () {
      test('returns built-in prompts after fresh DB', () async {
        final prompts = await repo.getAllPrompts();
        // The DB seeds 14+ built-in prompts on creation
        expect(prompts.length, greaterThanOrEqualTo(14));
      });
    });

    group('getBuiltInPrompts', () {
      test('returns only built-in prompts', () async {
        final builtIn = await repo.getBuiltInPrompts();
        expect(builtIn, isNotEmpty);
        expect(builtIn.every((p) => p.isBuiltIn), isTrue);
      });
    });

    group('getCustomPrompts', () {
      test('returns empty initially', () async {
        final custom = await repo.getCustomPrompts();
        expect(custom, isEmpty);
      });
    });

    group('createPrompt', () {
      test('creates a custom prompt', () async {
        final prompt = await repo.createPrompt(
          name: 'My Custom Prompt',
          content: 'You are a helpful assistant.',
        );

        expect(prompt.id, isPositive);
        expect(prompt.name, 'My Custom Prompt');
        expect(prompt.content, 'You are a helpful assistant.');
        expect(prompt.isBuiltIn, isFalse);
        expect(prompt.isDefault, isFalse);

        final custom = await repo.getCustomPrompts();
        expect(custom, hasLength(1));
        expect(custom.first.name, 'My Custom Prompt');
      });

      test('with isDefault clears previous default', () async {
        // Create first prompt as default
        final first = await repo.createPrompt(
          name: 'First Default',
          content: 'First content',
          isDefault: true,
        );
        expect(first.isDefault, isTrue);

        // Create second prompt as default
        final second = await repo.createPrompt(
          name: 'Second Default',
          content: 'Second content',
          isDefault: true,
        );
        expect(second.isDefault, isTrue);

        // First should no longer be default
        final updatedFirst = await repo.getPromptById(first.id);
        expect(updatedFirst!.isDefault, isFalse);

        // Only one default should exist
        final defaultPrompt = await repo.getDefaultPrompt();
        expect(defaultPrompt, isNotNull);
        expect(defaultPrompt!.id, second.id);
      });

      test('creates prompts without any skill toggles', () async {
        final prompt = await repo.createPrompt(
          name: 'Tool Prompt',
          content: 'Skills live on AgentChatSettings now',
        );

        expect(prompt.name, 'Tool Prompt');
      });
    });

    group('persona default model (v38)', () {
      test('createPrompt persists defaultModelKey', () async {
        final prompt = await repo.createPrompt(
          name: 'Coder',
          content: 'You write code.',
          defaultModelKey: 'openrouter:openai/gpt-4o',
        );
        expect(prompt.defaultModelKey, 'openrouter:openai/gpt-4o');
      });

      test('updatePrompt sets, keeps, and clears defaultModelKey', () async {
        final prompt = await repo.createPrompt(
          name: 'Writer',
          content: 'You write prose.',
        );
        expect(prompt.defaultModelKey, isNull);

        final set = await repo.updatePrompt(
          id: prompt.id,
          defaultModelKey: 'openrouter:anthropic/claude-sonnet-5',
        );
        expect(set.defaultModelKey, 'openrouter:anthropic/claude-sonnet-5');

        // An unrelated update leaves the model preference untouched.
        final renamed = await repo.updatePrompt(
          id: prompt.id,
          name: 'Novelist',
        );
        expect(renamed.defaultModelKey, 'openrouter:anthropic/claude-sonnet-5');

        final cleared = await repo.updatePrompt(
          id: prompt.id,
          clearDefaultModelKey: true,
        );
        expect(cleared.defaultModelKey, isNull);
      });

      test('export/import round-trips defaultModelKey', () async {
        await repo.createPrompt(
          name: 'Researcher',
          content: 'You research.',
          defaultModelKey: 'openrouter:openai/gpt-4o',
        );

        final exported = await repo.exportPromptsDocument();
        final json = (exported['prompts'] as List).singleWhere(
          (p) => p['name'] == 'Researcher',
        );
        expect(json['defaultModelKey'], 'openrouter:openai/gpt-4o');

        final otherDb = createTestDatabase();
        addTearDown(otherDb.close);
        final other = SystemPromptRepository(otherDb);
        await other.importPromptsDocument(exported);
        final imported = await other.getCustomPrompts();
        expect(
          imported.singleWhere((p) => p.name == 'Researcher').defaultModelKey,
          'openrouter:openai/gpt-4o',
        );
      });

      test('import tolerates payloads without defaultModelKey', () async {
        await repo.importPromptsDocument({
          'prompts': [
            {
              'name': 'Legacy',
              'content': 'From an old client',
              'isDefault': false,
              'updatedAt': '2025-01-01T00:00:00Z',
            },
          ],
        });
        final imported = await repo.getCustomPrompts();
        expect(
          imported.singleWhere((p) => p.name == 'Legacy').defaultModelKey,
          isNull,
        );
      });
    });

    group('deprecated skill columns (dropped in v35)', () {
      test('the four skill columns are gone from the schema', () async {
        final columns = await db
            .customSelect(
              "SELECT name FROM pragma_table_info('system_prompts')",
            )
            .get();
        final names = columns.map((r) => r.read<String>('name')).toList();
        expect(names, isNot(contains('tools_enabled')));
        expect(names, isNot(contains('web_search_tool_enabled')));
        expect(names, isNot(contains('task_manager_enabled')));
        expect(names, isNot(contains('calculator_enabled')));
      });

      test('sync export omits the four skill keys', () async {
        await repo.createPrompt(name: 'Exported', content: 'Content');

        final exported =
            (await repo.exportPromptsDocument())['prompts'] as List;
        expect(exported, hasLength(1));
        final json = exported.first as Map<String, dynamic>;
        expect(json.containsKey('toolsEnabled'), isFalse);
        expect(json.containsKey('webSearchToolEnabled'), isFalse);
        expect(json.containsKey('taskManagerEnabled'), isFalse);
        expect(json.containsKey('calculatorEnabled'), isFalse);
        expect(json['name'], 'Exported');
      });

      test('sync import tolerates legacy payloads with skill keys', () async {
        await repo.importPromptsDocument({
          'prompts': [
            {
              'name': 'Legacy Import',
              'content': 'From an old device',
              'isDefault': false,
              'toolsEnabled': true,
              'webSearchToolEnabled': true,
              'taskManagerEnabled': false,
              'calculatorEnabled': true,
              'updatedAt': '2025-01-01T00:00:00Z',
            },
          ],
        });

        final custom = await repo.getCustomPrompts();
        expect(custom, hasLength(1));
        expect(custom.first.name, 'Legacy Import');
      });
    });

    group('getDefaultPrompt', () {
      test('returns the default', () async {
        await repo.createPrompt(name: 'Non-Default', content: 'Not default');
        await repo.createPrompt(
          name: 'The Default',
          content: 'Default one',
          isDefault: true,
        );

        final defaultPrompt = await repo.getDefaultPrompt();
        expect(defaultPrompt, isNotNull);
        expect(defaultPrompt!.name, 'The Default');
      });

      test('returns null when no prompt is marked default', () async {
        // Clear any built-in defaults first
        await repo.clearDefaultPrompt();

        final defaultPrompt = await repo.getDefaultPrompt();
        expect(defaultPrompt, isNull);
      });
    });

    group('updatePrompt', () {
      test('changes name and content', () async {
        final prompt = await repo.createPrompt(
          name: 'Original Name',
          content: 'Original content',
        );

        final updated = await repo.updatePrompt(
          id: prompt.id,
          name: 'Updated Name',
          content: 'Updated content',
        );

        expect(updated.name, 'Updated Name');
        expect(updated.content, 'Updated content');
        expect(updated.id, prompt.id);
      });

      test('partial update only changes specified fields', () async {
        final prompt = await repo.createPrompt(
          name: 'My Prompt',
          content: 'My content',
          icon: '🤖',
        );

        final updated = await repo.updatePrompt(
          id: prompt.id,
          name: 'New Name',
        );

        expect(updated.name, 'New Name');
        expect(updated.content, 'My content');
      });
    });

    group('deletePrompt', () {
      test('removes prompt and returns true', () async {
        final prompt = await repo.createPrompt(
          name: 'To Delete',
          content: 'Will be gone',
        );

        final result = await repo.deletePrompt(prompt.id);
        expect(result, isTrue);

        final fetched = await repo.getPromptById(prompt.id);
        expect(fetched, isNull);
      });

      test('returns false for non-existent id', () async {
        final result = await repo.deletePrompt(99999);
        expect(result, isFalse);
      });

      test('reassigns default when deleting the default prompt', () async {
        // Clear built-in defaults
        await repo.clearDefaultPrompt();

        final prompt = await repo.createPrompt(
          name: 'Default To Delete',
          content: 'Content',
          isDefault: true,
        );

        final verify = await repo.getDefaultPrompt();
        expect(verify!.id, prompt.id);

        await repo.deletePrompt(prompt.id);

        // Another prompt should have become default
        final allPrompts = await repo.getAllPrompts();
        if (allPrompts.isNotEmpty) {
          final newDefault = await repo.getDefaultPrompt();
          // If there are remaining prompts, one should be default
          expect(newDefault, isNotNull);
        }
      });
    });

    group('setDefaultPrompt', () {
      test('sets isDefault on specified prompt', () async {
        // Clear existing defaults
        await repo.clearDefaultPrompt();

        final prompt = await repo.createPrompt(
          name: 'Soon Default',
          content: 'Will be default',
        );

        expect(prompt.isDefault, isFalse);

        await repo.setDefaultPrompt(prompt.id);

        final updated = await repo.getPromptById(prompt.id);
        expect(updated!.isDefault, isTrue);

        final defaultPrompt = await repo.getDefaultPrompt();
        expect(defaultPrompt!.id, prompt.id);
      });

      test('clears previous default when setting new one', () async {
        await repo.clearDefaultPrompt();

        final first = await repo.createPrompt(
          name: 'First',
          content: 'Content 1',
          isDefault: true,
        );
        final second = await repo.createPrompt(
          name: 'Second',
          content: 'Content 2',
        );

        await repo.setDefaultPrompt(second.id);

        final updatedFirst = await repo.getPromptById(first.id);
        expect(updatedFirst!.isDefault, isFalse);

        final updatedSecond = await repo.getPromptById(second.id);
        expect(updatedSecond!.isDefault, isTrue);
      });
    });
  });
}

/// The persona migration touches files only to seed SOUL from an edited
/// Assistant prompt, which these tests never have.
class _NoWorkspaceFiles extends Fake implements WorkspaceFileStore {}
