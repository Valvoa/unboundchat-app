// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import '../../../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late DriftTasksRepository repository;
  setUp(() {
    db = createTestDatabase();
    repository = DriftTasksRepository(db);
  });
  tearDown(() async {
    await db.close();
  });
  test(
    'ordered reads do not bypass reminder authority or leak rolled-back snapshots',
    () async {
      final at = DateTime.now().add(const Duration(days: 2));
      final result = await repository.apply(
        [
          const TaskList(),
          const TaskCreate(title: 'Must roll back'),
          const TaskList(),
          TaskCreate(title: 'Needs device permission', dueAt: at, remindAt: at),
        ],
        actor: TaskActor.agent,
        allowNotificationEffects: false,
      );
      expect(result.success, false);
      expect(result.failedIndex, 3);
      expect(result.error, taskNotificationAuthorityRequired);
      expect(result.changed, isEmpty);
      expect(result.lists, isEmpty);
      expect(await repository.list(), isEmpty);
    },
  );

  test(
    'effectful later operation rolls back earlier ordinary writes',
    () async {
      final at = DateTime.now().add(const Duration(days: 2));
      final result = await repository.apply(
        [
          const TaskCreate(title: 'Must roll back'),
          TaskCreate(title: 'Needs device permission', dueAt: at, remindAt: at),
        ],
        actor: TaskActor.agent,
        allowNotificationEffects: false,
      );
      expect(result.success, false);
      expect(result.failedIndex, 1);
      expect(result.error, taskNotificationAuthorityRequired);
      expect(await db.select(db.tasks).get(), isEmpty);
    },
  );
  test(
    'two operations on same row re-evaluate state within transaction',
    () async {
      final seed = await repository.apply([
        const TaskCreate(title: 'Original'),
      ], actor: TaskActor.user);
      final before = (await db.select(db.tasks).get()).single.toJson();
      final at = DateTime.now().add(const Duration(days: 2));
      final result = await repository.apply(
        [
          TaskUpdate(uuid: seed.changed.single.uuid, title: 'First edit'),
          TaskUpdate(uuid: seed.changed.single.uuid, dueAt: at, remindAt: at),
        ],
        actor: TaskActor.agent,
        allowNotificationEffects: false,
      );
      expect(result.success, false);
      expect(result.failedIndex, 1);
      expect((await db.select(db.tasks).get()).single.toJson(), before);
    },
  );
  test(
    'concurrent reminder inserted after memory-only success is revalidated next call',
    () async {
      final seed = await repository.apply([
        const TaskCreate(title: 'Ordinary'),
      ], actor: TaskActor.user);
      final id = seed.changed.single.uuid;
      final first = await repository.apply(
        [TaskUpdate(uuid: id, priority: TaskPriority.high)],
        actor: TaskActor.agent,
        allowNotificationEffects: false,
      );
      expect(first.success, true);
      final at = DateTime.now().add(const Duration(days: 2));
      expect(
        (await repository.apply([
          TaskUpdate(uuid: id, dueAt: at, remindAt: at),
        ], actor: TaskActor.user)).success,
        true,
      );
      final before = (await db.select(db.tasks).get()).single.toJson();
      final next = await repository.apply(
        [TaskComplete(id)],
        actor: TaskActor.agent,
        allowNotificationEffects: false,
      );
      expect(next.error, taskNotificationAuthorityRequired);
      expect((await db.select(db.tasks).get()).single.toJson(), before);
    },
  );
  test(
    'ordinary batch creates updates completes and deletes without notification authority',
    () async {
      final seed = await repository.apply(
        [const TaskCreate(title: 'Ordinary')],
        actor: TaskActor.agent,
        allowNotificationEffects: false,
      );
      expect(seed.success, true);
      final id = seed.changed.single.uuid;
      expect(
        (await repository.apply(
          [
            TaskUpdate(uuid: id, title: 'Changed'),
            TaskComplete(id),
            TaskDelete(id),
          ],
          actor: TaskActor.agent,
          allowNotificationEffects: false,
        )).success,
        true,
      );
      expect((await db.select(db.tasks).get()).single.isDeleted, true);
    },
  );
  for (final actor in [TaskActor.user, TaskActor.sync, TaskActor.migration]) {
    test('$actor retains explicit default reminder intent behavior', () async {
      final at = DateTime.fromMillisecondsSinceEpoch(
        DateTime.now().add(const Duration(days: 2)).millisecondsSinceEpoch ~/
            1000 *
            1000,
      );
      final result = await repository.apply([
        TaskCreate(title: 'Existing actor default', dueAt: at, remindAt: at),
      ], actor: actor);
      expect(result.success, true);
      expect(
        (await db.select(db.tasks).get())
            .single
            .remindAt!
            .millisecondsSinceEpoch,
        at.millisecondsSinceEpoch,
      );
    });
  }
}
