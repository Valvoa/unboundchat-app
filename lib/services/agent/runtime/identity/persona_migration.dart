// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../../core/database/built_in_prompts.dart';
import '../../../../core/database/database.dart';
import '../../../../features/workspace/domain/workspace_file_store.dart';
import '../../../../features/workspace/domain/workspace_path.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';

/// Moves the old agent voice into SOUL and retires workflow personas once.
class PersonaToIdentityMigration {
  const PersonaToIdentityMigration(this._db, this._files);

  final AppDatabase _db;
  final WorkspaceFileStore _files;
  static const migrationKey = 'personas_to_identity_v1';
  static const _scope = WorkspaceScopeBinding();
  static final _soulPath = WorkspacePath.parse('/home/SOUL.md');

  /// Returns true when this call completed the deterministic migration.
  ///
  /// A failure marks the ledger row `failed` and rethrows, so the caller logs
  /// it and the next pass retries. Malformed legacy settings JSON is such a
  /// failure: the old voice may still be in it, so it is not skipped.
  Future<bool> run({String? legacySettingsJson}) async {
    final prior = await (_db.select(
      _db.appDataMigrations,
    )..where((m) => m.migrationKey.equals(migrationKey))).getSingleOrNull();
    if (prior?.status == 'completed') return false;
    if (prior == null) {
      await _db
          .into(_db.appDataMigrations)
          .insert(
            AppDataMigrationsCompanion.insert(
              migrationKey: migrationKey,
              status: 'running',
              attempts: const Value(1),
              startedAt: Value(DateTime.now()),
            ),
          );
    } else {
      await (_db.update(
        _db.appDataMigrations,
      )..where((m) => m.migrationKey.equals(migrationKey))).write(
        AppDataMigrationsCompanion(
          status: const Value('running'),
          attempts: Value(prior.attempts + 1),
          startedAt: Value(DateTime.now()),
        ),
      );
    }
    try {
      await _migrate(legacySettingsJson);
      return true;
    } on Object {
      await _markFailed();
      rethrow;
    }
  }

  /// Seeds SOUL from an edited Assistant prompt that arrived after [run]
  /// completed, for example from a later sync pull.
  ///
  /// Only while no SOUL document has ever existed: a user who deleted SOUL
  /// keeps it deleted. Returns true when SOUL was written.
  Future<bool> seedSoulFromAssistantIfUnset() async {
    final soul = await _editedAssistantContent();
    if (soul == null) return false;
    final everExisted = await _db
        .customSelect(
          "SELECT 1 FROM workspace_files WHERE scope = 'home' AND path = ? "
          'LIMIT 1',
          variables: [Variable(_soulPath.relative)],
        )
        .getSingleOrNull();
    if (everExisted != null || await _files.stat(_scope, _soulPath) != null) {
      return false;
    }
    await _writeSoul(soul);
    return true;
  }

  Future<void> _migrate(String? legacySettingsJson) async {
    final prompts = await _db.select(_db.systemPrompts).get();
    String? voice;
    if (legacySettingsJson != null) {
      final Object? decoded;
      try {
        decoded = jsonDecode(legacySettingsJson);
      } on FormatException {
        // The exception text quotes the stored settings; keep it out of logs.
        throw StateError('persona_legacy_settings_malformed');
      }
      if (decoded is Map && decoded['persona'] is String) {
        voice = (decoded['persona'] as String).trim();
      }
    }
    final soul = voice?.isNotEmpty == true ? voice : _editedAssistant(prompts);
    var soulSeeded = false;
    if (soul != null &&
        soul.isNotEmpty &&
        await _files.stat(_scope, _soulPath) == null) {
      await _writeSoul(soul);
      soulSeeded = true;
    }

    final now = DateTime.now();
    var hidden = 0;
    await _db.transaction(() async {
      for (final prompt in prompts) {
        if (prompt.hiddenAt != null ||
            !retiredAgentPersonaKeys.contains(prompt.builtInKey)) {
          continue;
        }
        await (_db.update(
          _db.systemPrompts,
        )..where((p) => p.id.equals(prompt.id) & p.hiddenAt.isNull())).write(
          SystemPromptsCompanion(
            hiddenAt: Value(now),
            // A hidden persona cannot serve as the default. With none set the
            // app falls back to None, exactly as on a fresh install, and the
            // cleared flag travels to devices that never hid the persona.
            isDefault: const Value(false),
            updatedAt: Value(now),
            localRevision: Value(prompt.localRevision + 1),
            pendingSync: const Value(true),
          ),
        );
        hidden++;
      }
      await (_db.update(
        _db.appDataMigrations,
      )..where((m) => m.migrationKey.equals(migrationKey))).write(
        AppDataMigrationsCompanion(
          status: const Value('completed'),
          completedAt: Value(now),
          detailsJson: Value(
            jsonEncode({'hiddenPersonas': hidden, 'soulSeeded': soulSeeded}),
          ),
        ),
      );
    });
  }

  Future<String?> _editedAssistantContent() async =>
      _editedAssistant(await _db.select(_db.systemPrompts).get());

  String? _editedAssistant(List<SystemPrompt> prompts) {
    final assistant = prompts
        .where((p) => p.builtInKey == 'assistant' && !p.isDeleted)
        .firstOrNull;
    if (assistant == null) return null;
    if (assistant.content == builtInPromptsByKey['assistant']!.content) {
      return null;
    }
    final content = assistant.content.trim();
    return content.isEmpty ? null : content;
  }

  Future<void> _writeSoul(String soul) => _files.writeText(
    _scope,
    _soulPath,
    soul,
    actor: WorkspaceActor.migration,
    mimeType: 'text/markdown',
  );

  Future<void> _markFailed() async {
    try {
      await (_db.update(_db.appDataMigrations)
            ..where((m) => m.migrationKey.equals(migrationKey)))
          .write(const AppDataMigrationsCompanion(status: Value('failed')));
    } catch (error, stackTrace) {
      // The original failure is rethrown by the caller; this line records that
      // the ledger still says `running`, which the next pass also retries.
      AppLogger.instance.event(
        LogEvents.agentRuntimeLegacyMigrationFailed,
        fields: {
          'step': LogValue.token(migrationKey),
          'phase': LogValue.token('ledger_mark_failed'),
        },
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}
