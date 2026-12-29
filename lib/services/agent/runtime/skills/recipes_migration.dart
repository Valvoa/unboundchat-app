// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../../core/database/database.dart';
import '../../../../features/agent/data/repositories/agent_skill_store_repository.dart';
import '../../../../features/agent/domain/skills/skill_md_codec.dart';
import '../../../../features/agent/domain/skills/skill_model.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';

/// Moves authored recipes into the new skill store once per database.
class RecipesToSkillsMigration {
  const RecipesToSkillsMigration(this.database, this.skills);

  final AppDatabase database;
  final DriftSkillRepository skills;

  static const key = 'recipes_to_skills_v1';

  /// Imports every user and learned recipe that has no skill yet.
  ///
  /// A failure rolls the import back, marks the ledger row `failed` and
  /// rethrows, so the caller logs it and the next pass retries.
  Future<int> run() async {
    final marker = await (database.select(
      database.appDataMigrations,
    )..where((t) => t.migrationKey.equals(key))).getSingleOrNull();
    if (marker?.status == 'completed') return 0;
    try {
      return await _import(marker);
    } on Object {
      await _markFailed(marker);
      rethrow;
    }
  }

  Future<int> _import(AppDataMigration? marker) async {
    var count = 0;
    await database.transaction(() async {
      final recipes =
          await (database.select(database.agentSkillRecipes)..where(
                (t) => t.isBuiltIn.equals(false) & t.isDeleted.equals(false),
              ))
              .get();
      for (final recipe in recipes) {
        if (recipe.origin != 'user' && recipe.origin != 'learned') continue;
        final existing = await (database.select(
          database.agentSkills,
        )..where((t) => t.legacyRecipeId.equals(recipe.id))).getSingleOrNull();
        if (existing != null) continue;
        final slug = recipe.name
            .toLowerCase()
            .replaceAll(RegExp('[^a-z0-9_-]+'), '-')
            .replaceAll(RegExp(r'^-+|-+$'), '');
        final base = slug.isEmpty ? 'recipe' : slug;
        final name =
            '${base.substring(0, base.length.clamp(0, 50))}-${recipe.id}';
        final provenance = recipe.origin == 'learned'
            ? SkillProvenance.agent
            : SkillProvenance.user;
        final frontmatter = <String, Object?>{
          'name': name,
          'description': recipe.description?.trim().isNotEmpty == true
              ? recipe.description!.trim()
              : recipe.name,
          'metadata': {
            'unboundchat': {
              'legacy_recipe_name': recipe.name,
              if (recipe.metadata != null)
                'legacy_recipe_metadata': recipe.metadata,
            },
          },
        };
        final source = const SkillMdCodec().serialize(
          SkillMdDocument(frontmatter, recipe.bodyMarkdown),
        );
        final parsed = SkillPackage.fromSkillMd(source, provenance: provenance);
        final package = parsed.copyWith(
          state: recipe.origin == 'learned'
              ? SkillState.archived
              : SkillState.active,
        );
        await skills.importPackage(package, provenance: provenance);
        final row = await (database.select(
          database.agentSkills,
        )..where((t) => t.name.equals(name))).getSingle();
        await (database.update(database.agentSkills)
              ..where((t) => t.id.equals(row.id)))
            .write(AgentSkillsCompanion(legacyRecipeId: Value(recipe.id)));
        count++;
      }
      await database
          .into(database.appDataMigrations)
          .insertOnConflictUpdate(
            AppDataMigrationsCompanion.insert(
              migrationKey: key,
              status: 'completed',
              attempts: Value((marker?.attempts ?? 0) + 1),
              detailsJson: Value(jsonEncode({'migrated': count})),
              completedAt: Value(DateTime.now().toUtc()),
            ),
          );
    });
    await skills.refresh();
    return count;
  }

  Future<void> _markFailed(AppDataMigration? marker) async {
    try {
      await database
          .into(database.appDataMigrations)
          .insertOnConflictUpdate(
            AppDataMigrationsCompanion.insert(
              migrationKey: key,
              status: 'failed',
              attempts: Value((marker?.attempts ?? 0) + 1),
            ),
          );
    } catch (error, stackTrace) {
      // The import failure itself is rethrown to the caller; this records
      // that the ledger could not say so. The next pass retries either way.
      AppLogger.instance.event(
        LogEvents.agentRuntimeLegacyMigrationFailed,
        fields: {
          'step': LogValue.token(key),
          'phase': LogValue.token('ledger_mark_failed'),
        },
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}
