// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_batch_planner.dart';
import 'package:unboundchat/features/agent/domain/skills/skill_read_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_skill_store_repository.dart';
import 'package:unboundchat/services/agent/runtime/skills/bundled_skill_loader.dart';

import '../../../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('loads the shipped manifest and support files', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftSkillRepository(db);
    await BundledSkillLoader(rootBundle).sync(repository);
    final research = repository.getPackage('grounded-citations');
    expect(research, isNotNull);
    expect(research!.files.keys, contains('scripts/sources.js'));
    final count = (await repository.all()).length;
    expect(count, greaterThan(20));
    await BundledSkillLoader(rootBundle).sync(repository);
    expect((await repository.all()).length, count);
  });

  test(
    'every shipped listed name and file resolves in its captured store',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftSkillRepository(db);
      await BundledSkillLoader(rootBundle).sync(repository);
      final captured = await repository.snapshotForScope();
      final listed = buildSkillsList(await captured.all());
      final views = SkillReadSession(SkillReadLedger());
      for (final entry in listed) {
        final package = captured.getPackage(entry['name']! as String);
        expect(package, isNotNull);
        final main = views.view(package!);
        expect(main['success'], true);
        final linked = main['linked_files'] as Map? ?? {};
        for (final paths in linked.values) {
          for (final path in paths as List) {
            expect(
              views.view(package, filePath: path as String)['success'],
              true,
              reason: '${package.name}: $path',
            );
          }
        }
      }
    },
  );

  test('the weather skill reaches the prompt index without a PC', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repository = DriftSkillRepository(db);
    await BundledSkillLoader(rootBundle).sync(repository);
    // A phone chat: web and file tools, no terminal.
    final index = await repository.index(
      availableTools: const {'web_extract', 'clarify', 'skill_view'},
    );
    final weather = index['research']?.where((e) => e.name == 'weather');
    expect(weather, isNotNull);
    expect(weather!.single.description57, contains('weather'));
    expect(weather.single.description57, isNot(endsWith('...')));
  });
}
