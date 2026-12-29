// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_model.dart';

import '../../helpers/test_database.dart';

void main() {
  test(
    'skill subscription observes support file cohorts without head edits',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftSkillRepository(db);
      await repository.importPackage(
        SkillPackage.fromSkillMd(
          '---\nname: example\ndescription: Example\n---\nBody',
        ),
        provenance: SkillProvenance.user,
      );
      final originalHead = await db.select(db.agentSkills).getSingle();
      final captured = await repository.snapshotForScope();
      final events = StreamIterator(repository.watchAll());
      addTearDown(events.cancel);
      expect(await events.moveNext(), isTrue);
      expect(events.current.single.files, isEmpty);
      const path = 'references/guide.md';
      await db
          .into(db.agentSkillFiles)
          .insert(
            AgentSkillFilesCompanion.insert(
              skillId: originalHead.id,
              path: path,
              kind: 'references',
              content: 'First',
              sizeBytes: 5,
              contentHash: sha256.convert(utf8.encode('First')).toString(),
            ),
          );
      expect(
        await events.moveNext().timeout(const Duration(seconds: 2)),
        isTrue,
      );
      expect(events.current.single.files[path]?.content, 'First');
      await db
          .update(db.agentSkillFiles)
          .write(
            AgentSkillFilesCompanion(
              content: const Value('Second'),
              sizeBytes: const Value(6),
              contentHash: Value(
                sha256.convert(utf8.encode('Second')).toString(),
              ),
            ),
          );
      expect(
        await events.moveNext().timeout(const Duration(seconds: 2)),
        isTrue,
      );
      expect(events.current.single.files[path]?.content, 'Second');
      await db
          .update(db.agentSkillFiles)
          .write(const AgentSkillFilesCompanion(isDeleted: Value(true)));
      expect(
        await events.moveNext().timeout(const Duration(seconds: 2)),
        isTrue,
      );
      expect(events.current.single.files, isEmpty);
      expect(await db.select(db.agentSkills).getSingle(), originalHead);
      expect(captured.getPackage('example')?.files, isEmpty);
    },
  );
}
