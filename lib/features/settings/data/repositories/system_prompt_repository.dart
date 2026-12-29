// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/database/built_in_prompts.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/database/system_prompt_sync_identity.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/sync/queue/held_conversation_deletes.dart';

part 'system_prompt_sync_document.dart';

final systemPromptRepositoryProvider = Provider<SystemPromptRepository>((ref) {
  final database = ref.watch(databaseProvider);
  return SystemPromptRepository(database);
});

/// Provider for fetching a single system prompt by ID
final systemPromptByIdProvider = FutureProvider.family<SystemPrompt?, int>((
  ref,
  id,
) {
  final repository = ref.watch(systemPromptRepositoryProvider);
  return repository.getPromptById(id);
});

/// Repository for user-defined and built-in system prompts.
///
/// Backed by the `SystemPrompts` Drift table plus a SharedPreferences
/// entry for `last_synced_at` (used by the prompts sync flow). Seeds the
/// table with [builtInPrompts] on first access and exposes a CRUD
/// surface for the settings UI.
///
/// Wire [onPromptsChanged] from the sync layer to trigger a foreground
/// push when the user edits a prompt — the repository deliberately does
/// not call into the sync service directly to keep the dependency arrow
/// pointing inward.
class SystemPromptRepository {
  final AppDatabase _db;
  static const _lastSyncedAtKey = 'system_prompts_last_synced_at';
  String get _scopedLastSyncedAtKey =>
      localDataPreferenceKey(_db.localDataIdentity, _lastSyncedAtKey);

  /// Callback invoked when prompts are changed by the user (not during sync).
  /// Set this to trigger immediate sync when prompts change.
  void Function()? onPromptsChanged;

  SystemPromptRepository(this._db);

  /// Get all system prompts
  Future<List<SystemPrompt>> getAllPrompts() async {
    return (_db.select(_db.systemPrompts)
          ..where((p) => p.isDeleted.equals(false) & p.hiddenAt.isNull())
          ..orderBy([
            // Built-in prompts first, then by name
            (t) => OrderingTerm.asc(t.isBuiltIn),
            (t) => OrderingTerm.asc(t.name),
          ]))
        .get();
  }

  /// Get a system prompt by ID
  Future<SystemPrompt?> getPromptById(int id) async {
    return (_db.select(_db.systemPrompts)
          ..where((p) => p.id.equals(id) & p.isDeleted.equals(false)))
        .getSingleOrNull();
  }

  /// Get the default system prompt
  Future<SystemPrompt?> getDefaultPrompt() async {
    return (_db.select(_db.systemPrompts)..where(
          (p) =>
              p.isDefault.equals(true) &
              p.isDeleted.equals(false) &
              p.hiddenAt.isNull(),
        ))
        .getSingleOrNull();
  }

  /// Get all built-in prompts
  Future<List<SystemPrompt>> getBuiltInPrompts() async {
    return (_db.select(_db.systemPrompts)
          ..where(
            (p) =>
                p.isBuiltIn.equals(true) &
                p.isDeleted.equals(false) &
                p.hiddenAt.isNull(),
          )
          ..orderBy([(t) => OrderingTerm.asc(t.name)]))
        .get();
  }

  /// Get all custom (non built-in) prompts
  Future<List<SystemPrompt>> getCustomPrompts() async {
    return (_db.select(_db.systemPrompts)
          ..where((p) => p.isBuiltIn.equals(false) & p.isDeleted.equals(false))
          ..orderBy([(t) => OrderingTerm.asc(t.name)]))
        .get();
  }

  /// Create a new system prompt
  Future<SystemPrompt> createPrompt({
    required String name,
    required String content,
    String? icon,
    bool isDefault = false,
    String? defaultModelKey,
  }) async {
    final id = await _db.transaction(() async {
      // If this is the new default, unset any existing default
      if (isDefault) {
        await _clearDefaultPrompt();
      }

      return _db
          .into(_db.systemPrompts)
          .insert(
            SystemPromptsCompanion.insert(
              syncId: Value(const Uuid().v4()),
              pendingSync: const Value(true),
              name: name,
              content: content,
              icon: Value(icon),
              isDefault: Value(isDefault),
              isBuiltIn: const Value(false),
              defaultModelKey: Value(defaultModelKey),
            ),
          );
    });

    // Trigger sync callback
    await _updateLocalTimestamp();
    onPromptsChanged?.call();

    return (await getPromptById(id))!;
  }

  /// Update a system prompt
  Future<SystemPrompt> updatePrompt({
    required int id,
    String? name,
    String? content,
    String? icon,
    bool? isDefault,
    String? defaultModelKey,
    bool clearDefaultModelKey = false,
  }) async {
    await _db.transaction(() async {
      final existing = (await getPromptById(id))!;
      // Exclude this row so one user edit advances its revision only once.
      if (isDefault == true) {
        await _clearDefaultRows(exceptId: id);
      }

      await (_db.update(
        _db.systemPrompts,
      )..where((p) => p.id.equals(id))).write(
        SystemPromptsCompanion(
          name: name != null ? Value(name) : const Value.absent(),
          content: content != null ? Value(content) : const Value.absent(),
          icon: icon != null ? Value(icon) : const Value.absent(),
          isDefault: isDefault != null
              ? Value(isDefault)
              : const Value.absent(),
          defaultModelKey: clearDefaultModelKey
              ? const Value(null)
              : (defaultModelKey != null
                    ? Value(defaultModelKey)
                    : const Value.absent()),
          updatedAt: Value(DateTime.now()),
          localRevision: Value(existing.localRevision + 1),
          pendingSync: const Value(true),
        ),
      );
    });

    // Trigger sync callback
    await _updateLocalTimestamp();
    onPromptsChanged?.call();

    return (await getPromptById(id))!;
  }

  /// Reset a built-in prompt to its canonical definition.
  /// Returns the updated prompt, or null if not a built-in prompt.
  Future<SystemPrompt?> resetBuiltInPrompt(int id) async {
    final changed = await _db.transaction(() async {
      final prompt = await getPromptById(id);
      if (prompt == null || prompt.builtInKey == null) return false;

      final def = builtInPromptsByKey[prompt.builtInKey];
      if (def == null) return false;

      await (_db.update(
        _db.systemPrompts,
      )..where((p) => p.id.equals(id))).write(
        SystemPromptsCompanion(
          name: Value(def.name),
          content: Value(def.content),
          icon: Value(def.icon),
          updatedAt: Value(DateTime.now()),
          localRevision: Value(prompt.localRevision + 1),
          pendingSync: const Value(true),
        ),
      );

      return true;
    });
    if (!changed) return null;

    AppLogger.instance.event(
      LogEvents.settingsSystemPromptResetOk,
      fields: {
        'prompt': LogValue.ref(LogRef.rowId(id)),
        'builtIn': LogValue.flag(true),
      },
    );

    await _updateLocalTimestamp();
    onPromptsChanged?.call();

    return getPromptById(id);
  }

  /// Delete a system prompt
  Future<bool> deletePrompt(int id) async {
    final deleted = await _db.transaction(() async {
      final prompt = await getPromptById(id);
      if (prompt == null) return false;
      final now = DateTime.now();

      if (prompt.isDefault) {
        final replacement =
            await (_db.select(_db.systemPrompts)
                  ..where(
                    (p) =>
                        p.id.isNotValue(id) &
                        p.isDeleted.equals(false) &
                        p.hiddenAt.isNull(),
                  )
                  ..orderBy([(p) => OrderingTerm.asc(p.id)])
                  ..limit(1))
                .getSingleOrNull();
        if (replacement != null) {
          await (_db.update(
            _db.systemPrompts,
          )..where((p) => p.id.equals(replacement.id))).write(
            SystemPromptsCompanion(
              isDefault: const Value(true),
              updatedAt: Value(now),
              localRevision: Value(replacement.localRevision + 1),
              pendingSync: const Value(true),
            ),
          );
        }
      }

      // A held delete keeps the persona its server copy was pushed with; the
      // persona tombstone keeps the sync id that pull matches against.
      await (_db.update(_db.conversations)
            ..where((c) => c.systemPromptId.equals(id))
            ..where((c) => c.id.isNotInQuery(heldConversationDeleteIds(_db))))
          .write(const ConversationsCompanion(systemPromptId: Value(null)));
      await (_db.update(
        _db.systemPrompts,
      )..where((p) => p.id.equals(id))).write(
        SystemPromptsCompanion(
          isDeleted: const Value(true),
          pendingSync: const Value(true),
          localRevision: Value(prompt.localRevision + 1),
          updatedAt: Value(now),
        ),
      );
      return true;
    });
    if (!deleted) return false;
    await _updateLocalTimestamp();
    onPromptsChanged?.call();
    return true;
  }

  /// Set a prompt as the default
  Future<void> setDefaultPrompt(int id) async {
    await _db.transaction(() async {
      final prompt = await getPromptById(id);
      if (prompt == null) return;
      await _clearDefaultRows(exceptId: id);
      if (!prompt.isDefault) {
        await (_db.update(
          _db.systemPrompts,
        )..where((p) => p.id.equals(id))).write(
          SystemPromptsCompanion(
            isDefault: const Value(true),
            updatedAt: Value(DateTime.now()),
            localRevision: Value(prompt.localRevision + 1),
            pendingSync: const Value(true),
          ),
        );
      }
    });
    await _updateLocalTimestamp();
    onPromptsChanged?.call();
  }

  /// Clear any existing default prompt (public method)
  Future<void> clearDefaultPrompt() async {
    await _db.transaction(_clearDefaultPrompt);
    await _updateLocalTimestamp();
    onPromptsChanged?.call();
  }

  /// Clear defaults without notifying; the enclosing mutation owns its callback.
  Future<void> _clearDefaultPrompt() => _clearDefaultRows();

  Future<void> _clearDefaultRows({int? exceptId}) async {
    final defaults =
        await (_db.select(_db.systemPrompts)
              ..where(
                (p) => p.isDefault.equals(true) & p.isDeleted.equals(false),
              )
              ..where(
                (p) => exceptId == null
                    ? const Constant(true)
                    : p.id.isNotValue(exceptId),
              ))
            .get();
    final now = DateTime.now();
    for (final prompt in defaults) {
      await (_db.update(
        _db.systemPrompts,
      )..where((p) => p.id.equals(prompt.id))).write(
        SystemPromptsCompanion(
          isDefault: const Value(false),
          updatedAt: Value(now),
          localRevision: Value(prompt.localRevision + 1),
          pendingSync: const Value(true),
        ),
      );
    }
  }

  /// Watch all prompts (for reactive UI)
  Stream<List<SystemPrompt>> watchAllPrompts() {
    return (_db.select(_db.systemPrompts)
          ..where((p) => p.isDeleted.equals(false) & p.hiddenAt.isNull())
          ..orderBy([
            // Default first, then built-in, then by name
            (t) => OrderingTerm.desc(t.isDefault),
            (t) => OrderingTerm.desc(t.isBuiltIn),
            (t) => OrderingTerm.asc(t.name),
          ]))
        .watch();
  }

  // ============================================================
  // SYNC METHODS
  // ============================================================

  /// Export identity, deletion and built-in state for settings sync.
  Future<Map<String, dynamic>> exportPromptsDocument() =>
      _exportPromptsDocument();

  /// Merge a settings sync document atomically, without deleting by omission.
  Future<void> importPromptsDocument(Map<String, dynamic> document) =>
      _importPromptsDocument(document);

  /// Convert a SystemPrompt to JSON for sync. The deprecated per-prompt
  /// skill toggles are intentionally not exported.
  Map<String, dynamic> _promptToJson(SystemPrompt prompt) {
    return {
      'name': prompt.name,
      'content': prompt.content,
      if (prompt.icon != null) 'icon': prompt.icon,
      'isDefault': prompt.isDefault,
      if (prompt.defaultModelKey != null)
        'defaultModelKey': prompt.defaultModelKey,
      'createdAt': prompt.createdAt.toIso8601String(),
      'updatedAt': prompt.updatedAt.toIso8601String(),
    };
  }

  // ============================================================
  // TIMESTAMP METHODS FOR SYNC
  // ============================================================

  /// Update the local timestamp when prompts change
  Future<void> _updateLocalTimestamp() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _scopedLastSyncedAtKey,
      DateTime.now().toUtc().toIso8601String(),
    );
  }

  /// Get the local last synced timestamp
  Future<DateTime?> getLastSyncedAt() async {
    final prefs = await SharedPreferences.getInstance();
    final timestamp = prefs.getString(_scopedLastSyncedAtKey);
    if (timestamp == null) return null;
    return DateTime.tryParse(timestamp);
  }

  /// Update the local last synced timestamp (call after successful sync)
  Future<void> setLastSyncedAt(DateTime timestamp) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _scopedLastSyncedAtKey,
      timestamp.toUtc().toIso8601String(),
    );
  }
}
