// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/icon_classifier/conversation_icon_classifier.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/icon_classifier_asset.dart';
import '../../../helpers/silent_error_log_capture.dart';

void main() {
  late AppDatabase db;
  final logs = SilentErrorLogCapture();
  setUp(() {
    logs.install();
    logs.lines.clear();
    db = AppDatabase.forTesting(NativeDatabase.memory());
  });
  tearDown(() async {
    await db.close();
    logs.clear();
  });

  Future<int> chat({
    String? emoji,
    bool deleted = false,
    ConversationKind kind = ConversationKind.hermesRelay,
  }) => db
      .into(db.conversations)
      .insert(
        ConversationsCompanion.insert(
          title: 'private-canary',
          emoji: Value(emoji),
          isDeleted: Value(deleted),
          kind: Value(kind),
        ),
      );

  Future<String?> icon(int id) async => (await (db.select(
    db.conversations,
  )..where((t) => t.id.equals(id))).getSingle()).emoji;

  DriftHermesMessengerRepository repository({
    ConversationIconClassifier? classifier,
    bool Function()? current,
  }) => DriftHermesMessengerRepository(
    db,
    iconClassifier:
        classifier ??
        ConversationIconClassifier(loadAsset: () async => testIconAsset()),
    iconOwnerIsCurrent: current,
  );

  test('existing Hermes chat without an icon gets one', () async {
    final id = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: 'private-canary',
            kind: const Value(ConversationKind.hermesRelay),
          ),
        );
    final repo = DriftHermesMessengerRepository(
      db,
      iconClassifier: ConversationIconClassifier(
        loadAsset: () async => testIconAsset(),
      ),
    );
    await repo.backfillConversationIcons();
    final row = await (db.select(
      db.conversations,
    )..where((t) => t.id.equals(id))).getSingle();
    expect(row.emoji, 'phosphor:briefcase@navy');
  });

  test(
    'every non-empty icon stays byte for byte, including manual metadata',
    () async {
      const values = [
        'phosphor:heart@rose;manual;automatic=',
        'phosphor:calculator@green',
        '🧡',
        ' ',
      ];
      final ids = [for (final value in values) await chat(emoji: value)];
      final empty = await chat(emoji: '');
      await repository().backfillConversationIcons();
      for (var i = 0; i < ids.length; i++) {
        expect(await icon(ids[i]), values[i]);
      }
      expect(await icon(empty), 'phosphor:briefcase@navy');
      expect(logs.lines.join('\n'), contains('candidates=1'));
    },
  );

  test('deleted and ordinary chats are skipped', () async {
    final deleted = await chat(deleted: true);
    final ordinary = await chat(kind: ConversationKind.local);
    await repository().backfillConversationIcons();
    expect(await icon(deleted), isNull);
    expect(await icon(ordinary), isNull);
    expect(logs.lines.join('\n'), contains('candidates=0'));
  });

  test(
    'completion marker survives repository replacement and prevents rerun',
    () async {
      final first = await chat();
      await repository().backfillConversationIcons();
      expect(await icon(first), isNotNull);
      final later = await chat();
      logs.lines.clear();
      final repo = repository();
      await Future.wait([
        repo.backfillConversationIcons(),
        repo.backfillConversationIcons(),
      ]);
      expect(await icon(later), isNull);
      expect(
        logs.lines.join('\n'),
        isNot(contains('icon_classifier_choose.started')),
      );
      expect(await db.select(db.syncState).get(), hasLength(1));
    },
  );

  test(
    'a changed model asset reruns once and still preserves set icons',
    () async {
      final first = await chat();
      await repository().backfillConversationIcons();
      final oldMarker =
          (await db.select(db.syncState).getSingle()).lastSyncCursor;
      final missing = await chat();
      final changed = ConversationIconClassifier(
        loadAsset: () async => testIconAsset(biasValue: 11),
      );
      await repository(classifier: changed).backfillConversationIcons();
      expect(await icon(first), 'phosphor:briefcase@navy');
      expect(await icon(missing), 'phosphor:briefcase@navy');
      expect(
        (await db.select(db.syncState).getSingle()).lastSyncCursor,
        isNot(oldMarker),
      );
      final later = await chat();
      await repository(classifier: changed).backfillConversationIcons();
      expect(await icon(later), isNull);
    },
  );

  test(
    'model loading cancelled by account switch writes no icon or marker',
    () async {
      final id = await chat();
      var current = true;
      final loading = Completer<void>();
      final asset = Completer<Uint8List>();
      final repo = repository(
        current: () => current,
        classifier: ConversationIconClassifier(
          loadAsset: () {
            loading.complete();
            return asset.future;
          },
        ),
      );
      final work = repo.backfillConversationIcons();
      await loading.future;
      current = false;
      asset.complete(testIconAsset());
      await work;
      expect(await icon(id), isNull);
      expect(await db.select(db.syncState).get(), isEmpty);
      expect(
        logs.lines.join('\n'),
        contains('model.icon_classifier_backfill.cancelled'),
      );
      expect(logs.lines.join('\n'), isNot(contains('private-canary')));
    },
  );

  test(
    'account switch during assignment stops the batch before any old write',
    () async {
      final ids = [for (var i = 0; i < 30; i++) await chat()];
      var current = true;
      AppLogger.instance.installSessionSink((line) {
        logs.lines.add(line);
        if (line.contains('event=model.icon_classifier_choose.started')) {
          current = false;
        }
      });
      await repository(current: () => current).backfillConversationIcons();
      for (final id in ids) {
        expect(await icon(id), isNull);
      }
      expect(await db.select(db.syncState).get(), isEmpty);
      expect(
        logs.lines.join('\n'),
        contains('model.icon_classifier_backfill.cancelled'),
      );
      expect(
        logs.lines.where(
          (l) => l.contains('event=model.icon_classifier_choose.started'),
        ),
        hasLength(1),
      );
    },
  );

  test(
    'batches are at most 25 and logs contain counts, never chat content',
    () async {
      for (var i = 0; i < 52; i++) {
        await chat();
      }
      await repository().backfillConversationIcons();
      final progress = logs.lines
          .where(
            (l) => l.contains('event=model.icon_classifier_backfill.progress'),
          )
          .toList();
      expect(progress, hasLength(3));
      expect(progress[0], contains('batchCount=25'));
      expect(progress[1], contains('batchCount=25'));
      expect(progress[2], contains('batchCount=2'));
      final finished = logs.lines.singleWhere(
        (l) => l.contains('event=model.icon_classifier_backfill.ok'),
      );
      expect(finished, contains('candidates=52'));
      expect(finished, contains('assigned=52'));
      expect(finished, contains('skippedManual=0'));
      expect(finished, contains('failed=0'));
      expect(finished, contains('elapsedMs='));
      final text = logs.lines.join('\n');
      expect(text, isNot(contains('private-canary')));
      expect(text, isNot(contains('briefcase')));
      expect(text, isNot(contains('phosphor:')));
    },
  );

  test('late manual choice is not touched and is counted', () async {
    final id = await chat();
    Future<int>? manualWrite;
    const manual = 'phosphor:heart@rose;manual;automatic=';
    AppLogger.instance.installSessionSink((line) {
      logs.lines.add(line);
      if (line.contains('event=model.icon_classifier_choose.started')) {
        manualWrite =
            (db.update(db.conversations)..where((t) => t.id.equals(id))).write(
              const ConversationsCompanion(emoji: Value(manual)),
            );
      }
    });
    await repository().backfillConversationIcons();
    await manualWrite;
    expect(await icon(id), manual);
    expect(logs.lines.join('\n'), contains('skippedManual=1'));
    expect(logs.lines.join('\n'), contains('assigned=0'));
  });

  test(
    'a failed write is counted, logged, and leaves no completion marker',
    () async {
      final id = await chat();
      await db.customStatement(
        "CREATE TRIGGER refuse_icon BEFORE UPDATE OF emoji ON conversations "
        "BEGIN SELECT RAISE(ABORT, 'private-canary'); END",
      );
      await repository().backfillConversationIcons();
      expect(await icon(id), isNull);
      expect(await db.select(db.syncState).get(), isEmpty);
      final text = logs.lines.join('\n');
      expect(text, contains('model.icon_classifier_persist.failed'));
      expect(text, contains('failed=1'));
      expect(text, contains('errorRuntimeType='));
      expect(text, contains('errorCode=async_read_failed'));
      expect(text, isNot(contains('private-canary')));
      await db.customStatement('DROP TRIGGER refuse_icon');
      await repository().backfillConversationIcons();
      expect(await icon(id), 'phosphor:briefcase@navy');
    },
  );

  test(
    'failed model load is logged without a false completion marker',
    () async {
      final id = await chat();
      await repository(
        classifier: ConversationIconClassifier(
          loadAsset: () async => throw StateError('private-canary'),
        ),
      ).backfillConversationIcons();
      expect(await icon(id), isNull);
      expect(await db.select(db.syncState).get(), isEmpty);
      final text = logs.lines.join('\n');
      expect(text, contains('model.icon_classifier_backfill.failed'));
      expect(text, contains('failed=1'));
      expect(text, contains('errorRuntimeType=StateError'));
      expect(text, contains('errorCode=async_read_failed'));
      expect(text, isNot(contains('private-canary')));
    },
  );

  test(
    'model timeout stays unknown and does not mark backfill complete',
    () async {
      final id = await chat();
      final asset = Completer<Uint8List>();
      await repository(
        classifier: ConversationIconClassifier(
          loadAsset: () => asset.future,
          loadWithin: const Duration(milliseconds: 5),
        ),
      ).backfillConversationIcons();
      asset.complete(testIconAsset());
      expect(await icon(id), isNull);
      expect(await db.select(db.syncState).get(), isEmpty);
      final text = logs.lines.join('\n');
      expect(text, contains('model.icon_classifier_backfill.timed_out'));
      expect(text, isNot(contains('model.icon_classifier_backfill.failed')));
      expect(text, contains('errorRuntimeType='));
      expect(text, contains('errorCode=async_read_failed'));
    },
  );

  test(
    'completion in one partition does not skip a second partition',
    () async {
      await chat();
      await repository().backfillConversationIcons();
      final other = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(other.close);
      final id = await other
          .into(other.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'private-canary',
              kind: const Value(ConversationKind.hermesRelay),
            ),
          );
      await DriftHermesMessengerRepository(
        other,
        iconClassifier: ConversationIconClassifier(
          loadAsset: () async => testIconAsset(),
        ),
      ).backfillConversationIcons();
      final row = await (other.select(
        other.conversations,
      )..where((t) => t.id.equals(id))).getSingle();
      expect(row.emoji, 'phosphor:briefcase@navy');
      expect(await other.select(other.syncState).get(), hasLength(1));
    },
  );

  for (final leaveHome in [false, true]) {
    test(
      '${leaveHome ? 'Home' : 'partition'} departure cancels backfill during model load',
      () async {
        final id = await chat();
        final loading = Completer<void>();
        final asset = Completer<Uint8List>();
        final container = ProviderContainer(
          overrides: [
            databaseProvider.overrideWithValue(db),
            conversationIconClassifierProvider.overrideWithValue(
              ConversationIconClassifier(
                loadAsset: () {
                  loading.complete();
                  return asset.future;
                },
              ),
            ),
            hermesIconBackfillStartDelayProvider.overrideWithValue(
              Duration.zero,
            ),
          ],
        );
        addTearDown(container.dispose);
        final old = container.read(hermesE2eRepositoryProvider);
        final trigger = container.listen(
          hermesIconBackfillTriggerProvider,
          (_, _) {},
        );
        addTearDown(trigger.close);
        await loading.future;
        if (leaveHome) {
          trigger.close();
        } else {
          container
              .read(localDataPartitionAccessProvider.notifier)
              .setAccess(LocalDataPartitionAccess.switching);
        }
        asset.complete(testIconAsset());
        await old.settleIconAssignments();
        expect(await icon(id), isNull);
        expect(await db.select(db.syncState).get(), isEmpty);
        expect(
          logs.lines.join('\n'),
          contains('model.icon_classifier_backfill.cancelled'),
        );
      },
    );
  }

  test('Home departure during assignment prevents the old write', () async {
    final id = await chat();
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        conversationIconClassifierProvider.overrideWithValue(
          ConversationIconClassifier(loadAsset: () async => testIconAsset()),
        ),
        hermesIconBackfillStartDelayProvider.overrideWithValue(Duration.zero),
      ],
    );
    addTearDown(container.dispose);
    final repo = container.read(hermesE2eRepositoryProvider);
    final trigger = container.listen(
      hermesIconBackfillTriggerProvider,
      (_, _) {},
    );
    addTearDown(trigger.close);
    AppLogger.instance.installSessionSink((line) {
      logs.lines.add(line);
      if (line.contains('event=model.icon_classifier_choose.started')) {
        trigger.close();
      }
    });
    await Future<void>.delayed(Duration.zero);
    await repo.settleIconAssignments();
    expect(await icon(id), isNull);
    expect(await db.select(db.syncState).get(), isEmpty);
    expect(
      logs.lines.join('\n'),
      contains('model.icon_classifier_backfill.cancelled'),
    );
  });

  test('a refused completion marker is logged and can retry safely', () async {
    final id = await chat();
    await db.customStatement(
      "CREATE TRIGGER refuse_marker BEFORE INSERT ON sync_state "
      "BEGIN SELECT RAISE(ABORT, 'private-canary'); END",
    );
    await repository().backfillConversationIcons();
    expect(await icon(id), 'phosphor:briefcase@navy');
    expect(await db.select(db.syncState).get(), isEmpty);
    final text = logs.lines.join('\n');
    expect(text, contains('model.icon_classifier_backfill.failed'));
    expect(text, contains('errorRuntimeType='));
    expect(text, contains('errorCode=async_read_failed'));
    expect(text, isNot(contains('private-canary')));
    await db.customStatement('DROP TRIGGER refuse_marker');
    await repository().backfillConversationIcons();
    expect(await db.select(db.syncState).get(), hasLength(1));
  });

  test(
    'Home trigger starts once while ready; switching and repository reads do not',
    () async {
      final id = await chat();
      var loads = 0;
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          conversationIconClassifierProvider.overrideWithValue(
            ConversationIconClassifier(
              loadAsset: () async {
                loads++;
                return testIconAsset();
              },
            ),
          ),
          hermesIconBackfillStartDelayProvider.overrideWithValue(Duration.zero),
        ],
      );
      addTearDown(container.dispose);
      final initial = container.read(hermesE2eRepositoryProvider);
      await Future<void>.delayed(Duration.zero);
      await initial.settleIconAssignments();
      expect(loads, 0);
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.switching);
      final inactive = container.read(hermesE2eRepositoryProvider);
      final trigger = container.listen(
        hermesIconBackfillTriggerProvider,
        (_, _) {},
      );
      addTearDown(trigger.close);
      await Future<void>.delayed(Duration.zero);
      await inactive.settleIconAssignments();
      expect(await icon(id), isNull);
      expect(loads, 0);
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      await container.pump();
      final active = container.read(hermesE2eRepositoryProvider);
      // The start timer fires on the next turn of the event loop.
      await Future<void>.delayed(Duration.zero);
      await active.settleIconAssignments();
      expect(await icon(id), 'phosphor:briefcase@navy');
      expect(loads, 1);
      final later = await chat();
      await Future<void>.delayed(Duration.zero);
      await active.settleIconAssignments();
      expect(await icon(later), isNull);
      expect(
        logs.lines.where(
          (line) =>
              line.contains('event=model.icon_classifier_backfill.started'),
        ),
        hasLength(1),
      );
    },
  );

  testWidgets('Home departure cancels the delay before container teardown', (
    tester,
  ) async {
    var loads = 0;
    final container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(db),
        conversationIconClassifierProvider.overrideWithValue(
          ConversationIconClassifier(
            loadAsset: () async {
              loads++;
              return testIconAsset();
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    container.read(hermesE2eRepositoryProvider);
    final trigger = container.listen(
      hermesIconBackfillTriggerProvider,
      (_, _) {},
    );
    await tester.pump(const Duration(seconds: 7));
    expect(loads, 0);
    trigger.close();
    await tester.pump(Duration.zero);
    // The container deliberately outlives the binding's pending-timer check.
    expect(loads, 0);
  });
}
