// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/projects/presentation/providers/runtime_project_providers.dart';
import 'package:unboundchat/features/projects/presentation/providers/project_providers.dart';
import '../../../helpers/test_provider_overrides.dart';

void main() {
  for (final (label, projectList) in [
    ('runtime', runtimeProjectChatsProvider),
    ('shared', conversationsByProjectProvider),
  ]) {
    test(
      '$label project list hides empty agents while bookkeeping retains them',
      () async {
        final setup = createTestOverrides();
        final db = setup.db;
        final scope = ProviderContainer(overrides: setup.overrides);
        addTearDown(() async {
          scope.dispose();
          await db.close();
        });
        await db.customStatement(
          "INSERT INTO projects (id,name) VALUES (1,'Project')",
        );
        await db.customStatement(
          "INSERT INTO conversations (id,title,kind,project_id) VALUES (1,'Normal','local',1),(2,'Empty agent','hermesRelay',1)",
        );
        final changes = StreamController<List<Conversation>>();
        final runtime = scope.listen(projectList(1), (_, next) {
          if (next.hasValue) changes.add(next.requireValue);
        });
        final updates = StreamIterator(changes.stream);
        addTearDown(() async {
          await updates.cancel();
          await changes.close();
        });
        final shared = scope.listen(
          conversationsByProjectProvider(1),
          (_, _) {},
        );
        addTearDown(runtime.close);
        addTearDown(shared.close);
        await updates.moveNext();
        expect((await scope.read(projectList(1).future)).map((c) => c.id), [1]);
        expect(
          (await scope.read(
            conversationsByProjectProvider(1).future,
          )).map((c) => c.id),
          [1],
        );
        expect(
          await scope
              .read(conversationRepositoryProvider)
              .watchConversationsByProject(1)
              .first,
          hasLength(2),
        );
        expect(updates.current, hasLength(1));
        // A live message admits the agent; a deleted message does not.
        await db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: 2,
                role: MessageRole.system,
                content: 'Live',
                status: MessageStatus.sent,
              ),
            );
        await updates.moveNext();
        expect(updates.current, hasLength(2));
        await db
            .update(db.messages)
            .write(const MessagesCompanion(isDeleted: Value(true)));
        await updates.moveNext();
        expect(updates.current, hasLength(1));
      },
    );
  }
  test('project count follows live message visibility changes', () async {
    final setup = createTestOverrides();
    final db = setup.db;
    final scope = ProviderContainer(overrides: setup.overrides);
    final changes = StreamController<int>();
    final updates = StreamIterator(changes.stream);
    await db.customStatement(
      "INSERT INTO projects (id,name) VALUES (1,'Project')",
    );
    await db.customStatement(
      "INSERT INTO conversations (id,title,kind,project_id) VALUES (1,'Normal','local',1),(2,'Empty agent','hermesRelay',1)",
    );
    final subscription = scope.listen(projectConversationCountProvider(1), (
      _,
      next,
    ) {
      if (next is AsyncData<int>) changes.add(next.value);
    });
    addTearDown(() async {
      subscription.close();
      await updates.cancel();
      await changes.close();
      scope.dispose();
      await db.close();
    });
    await updates.moveNext();
    expect(updates.current, 1);
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: 2,
            role: MessageRole.assistant,
            content: 'Live',
            status: MessageStatus.sent,
          ),
        );
    await updates.moveNext();
    expect(updates.current, 2);
    await db
        .update(db.messages)
        .write(const MessagesCompanion(isDeleted: Value(true)));
    await updates.moveNext();
    expect(updates.current, 1);
  });
}
