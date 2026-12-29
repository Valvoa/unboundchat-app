// SPDX-License-Identifier: MIT
part of 'system_prompt_repository.dart';

/// Compare remote state to local state without depending on arrival order.
int _comparePromptState(
  DateTime time,
  int revision,
  bool deleted,
  String syncId,
  SystemPrompt local,
) {
  final byTime = time.toUtc().compareTo(local.updatedAt.toUtc());
  if (byTime != 0) return byTime;
  final byRevision = revision.compareTo(local.localRevision);
  if (byRevision != 0) return byRevision;
  if (deleted != local.isDeleted) return deleted ? 1 : -1;
  return syncId.compareTo(local.syncId ?? '');
}

// Equal clocks/revisions can occur on two offline devices editing the same id.
// Resolve the remaining tie by a fixed-order encoding of every effective synced
// value, rather than arrival order. Tombstone payloads carry only the name/key.
int _comparePromptPayload(
  Map<String, dynamic> entry,
  bool deleted,
  SystemPrompt local,
) {
  final remoteName = entry['name'] as String? ?? local.name;
  if (deleted) {
    return jsonEncode([
      remoteName,
      local.builtInKey,
    ]).compareTo(jsonEncode([local.name, local.builtInKey]));
  }
  // Drift persists DateTimes at second precision. Normalize the remote value
  // before comparing so a subsecond transport timestamp cannot win forever.
  int storedTime(DateTime value) =>
      value.toUtc().millisecondsSinceEpoch ~/ 1000;
  final createdAt =
      DateTime.tryParse(entry['createdAt'] as String? ?? '') ?? local.createdAt;
  return jsonEncode([
    remoteName,
    entry['content'] as String,
    entry['icon'] as String?,
    entry['isDefault'] as bool? ?? false,
    entry['defaultModelKey'] as String?,
    storedTime(createdAt),
    local.builtInKey,
  ]).compareTo(
    jsonEncode([
      local.name,
      local.content,
      local.icon,
      local.isDefault,
      local.defaultModelKey,
      storedTime(local.createdAt),
      local.builtInKey,
    ]),
  );
}

extension _SystemPromptSyncDocument on SystemPromptRepository {
  Future<Map<String, dynamic>> _exportPromptsDocument() =>
      _db.transaction(() async {
        // File imports from older builds can leave identity unset.
        final rows = await _db.select(_db.systemPrompts).get();
        final taken = {for (final row in rows) ?row.syncId};
        for (final row in rows.where((p) => p.syncId == null)) {
          // A built-in must take the id every other device derives for its
          // key; a random one would publish a second copy of that persona.
          final key = row.builtInKey;
          final canonical = row.isBuiltIn && key != null
              ? builtInSystemPromptSyncId(key)
              : null;
          final syncId = canonical != null && taken.add(canonical)
              ? canonical
              : _unusedSyncId(taken);
          await (_db.update(_db.systemPrompts)
                ..where((p) => p.id.equals(row.id)))
              .write(SystemPromptsCompanion(syncId: Value(syncId)));
        }
        final identified = await (_db.select(
          _db.systemPrompts,
        )..orderBy([(p) => OrderingTerm.asc(p.syncId)])).get();
        final prompts = <Map<String, dynamic>>[];
        final tombstones = <Map<String, dynamic>>[];
        final builtIns = <Map<String, dynamic>>[];
        for (final row in identified) {
          // Installation time is not a user edit and must not travel as one.
          if (_isUneditedSeed(row)) continue;
          final metadata = <String, dynamic>{
            'syncId': row.syncId,
            'updatedAt': row.updatedAt.toUtc().toIso8601String(),
            'revision': row.localRevision,
          };
          if (row.isDeleted) {
            tombstones.add({
              ...metadata,
              if (row.name.isNotEmpty) 'name': row.name,
              if (row.builtInKey != null) 'builtInKey': row.builtInKey,
            });
          } else {
            final state = <String, dynamic>{
              ..._promptToJson(row),
              ...metadata,
              'createdAt': row.createdAt.toUtc().toIso8601String(),
              'defaultModelKey': row.defaultModelKey,
            };
            if (row.isBuiltIn) {
              builtIns.add({...state, 'builtInKey': row.builtInKey});
            } else {
              prompts.add(state);
            }
          }
        }
        AppLogger.instance.event(
          LogEvents.settingsSystemPromptExportTrace,
          fields: {
            'phase': LogValue.token('summary'),
            'customCount': LogValue.count(prompts.length),
            'builtInCount': LogValue.count(builtIns.length),
          },
        );
        return canonicalizePromptsDocument({
          'v': 2,
          'prompts': prompts,
          'tombstones': tombstones,
          'builtInStates': builtIns,
        });
      });

  // Malformed input is skipped and logged, never thrown: one bad cloud
  // document would otherwise fail every cycle, and the settings types synced
  // after personas with it.
  Future<void> _importPromptsDocument(Map<String, dynamic> document) async {
    if (!isSupportedPromptsDocument(document)) {
      _logImportDegraded('unsupported_version');
      return;
    }
    final isV2 = document['v'] == 2;
    final prompts = _promptEntries(
      document['prompts'],
      onSkip: _logImportDegraded,
    );
    final tombstones = isV2
        ? _promptEntries(document['tombstones'], onSkip: _logImportDegraded)
        : <Map<String, dynamic>>[];
    final builtIns = isV2
        ? _promptEntries(document['builtInStates'], onSkip: _logImportDegraded)
        : <Map<String, dynamic>>[];
    AppLogger.instance.event(
      LogEvents.settingsSystemPromptImportStarted,
      fields: {
        'promptCount': LogValue.count(prompts.length),
        'clearExisting': LogValue.flag(false),
      },
    );
    await _db.transaction(() async {
      final consumed = <int>{};
      // Record deletions before considering any legacy live copies.
      for (final entry in tombstones) {
        await _mergePromptEntry(
          entry,
          isV2: true,
          deleted: true,
          consumed: consumed,
        );
      }
      for (final entry in [
        ...prompts,
        ...builtIns.where(
          (entry) => builtInPromptsByKey.containsKey(entry['builtInKey']),
        ),
      ]) {
        await _mergePromptEntry(
          entry,
          isV2: isV2,
          deleted: false,
          consumed: consumed,
        );
      }
      final defaults =
          await (_db.select(_db.systemPrompts)..where(
                (p) => p.isDefault.equals(true) & p.isDeleted.equals(false),
              ))
              .get();
      // A persona retired on this device is hidden and can never serve as
      // its default, so a claim on it, however new, is dropped. Without a
      // visible default left the app falls back to None, exactly as on a
      // fresh install; a hidden default would only make every lookup miss.
      final visible = defaults.where((p) => p.hiddenAt == null).toList()
        ..sort(
          (a, b) => _comparePromptState(
            b.updatedAt,
            b.localRevision,
            false,
            b.syncId ?? '',
            a,
          ),
        );
      for (final loser in [
        ...defaults.where((p) => p.hiddenAt != null),
        ...visible.skip(1),
      ]) {
        await (_db.update(
          _db.systemPrompts,
        )..where((p) => p.id.equals(loser.id))).write(
          const SystemPromptsCompanion(
            isDefault: Value(false),
            pendingSync: Value(true),
          ),
        );
      }
    });
  }

  /// A legacy pre-rename copy cannot be matched and may reappear once.
  /// It gets a fresh id; deleting it again records its exact old name.
  /// Never widen name matching: that could hide an unrelated persona.
  Future<void> _mergePromptEntry(
    Map<String, dynamic> entry, {
    required bool isV2,
    required bool deleted,
    required Set<int> consumed,
  }) async {
    final name = entry['name'] as String?;
    final content = entry['content'] as String?;
    final key = entry['builtInKey'] as String?;
    final remoteId = isV2 ? entry['syncId'] as String? : null;
    if (key != null && !builtInPromptsByKey.containsKey(key)) return;
    if (isV2 && (remoteId == null || remoteId.isEmpty)) {
      _logImportDegraded('missing_sync_id');
      return;
    }
    if (!deleted && (name == null || name.isEmpty || content == null)) {
      AppLogger.instance.event(
        LogEvents.settingsSystemPromptImportDegraded,
        fields: {
          'reason': LogValue.token(
            name == null || name.isEmpty ? 'missing_name' : 'missing_content',
          ),
        },
      );
      return;
    }
    final parsedTime = DateTime.tryParse(entry['updatedAt'] as String? ?? '');
    // Rank the precision that survives SQLite persistence. Otherwise a
    // replayed fractional timestamp always appears newer than its stored copy.
    final time = DateTime.fromMillisecondsSinceEpoch(
      ((parsedTime?.millisecondsSinceEpoch ?? 0) ~/ 1000) * 1000,
      isUtc: true,
    );
    final revision = entry['revision'] as int? ?? 0;
    final rows =
        await (_db.select(_db.systemPrompts)..orderBy([
              (p) => OrderingTerm.asc(p.syncId),
              (p) => OrderingTerm.asc(p.id),
            ]))
            .get();
    // V1 had no stable built-in identity. Match the retired text as well as
    // its name: a user prompt with the same name remains independent.
    if (!isV2 &&
        !deleted &&
        key == null &&
        rows.any(
          (p) =>
              p.isBuiltIn &&
              retiredAgentPersonaKeys.contains(p.builtInKey) &&
              p.name == name &&
              (p.content == content ||
                  builtInPromptsByKey[p.builtInKey]?.content == content),
        )) {
      AppLogger.instance.event(
        LogEvents.settingsSystemPromptImportTrace,
        fields: {'phase': LogValue.token('legacy_retired_builtin_skipped')},
      );
      return;
    }
    SystemPrompt? existing;
    if (remoteId != null) {
      existing = rows.where((p) => p.syncId == remoteId).firstOrNull;
    }
    if (existing == null && key != null) {
      existing = rows
          .where((p) => p.builtInKey == key && !consumed.contains(p.id))
          .firstOrNull;
    }
    // An unknown tombstone must never delete an unrelated live name match.
    if (remoteId == null && existing == null && !deleted && key == null) {
      existing = rows
          .where(
            (p) =>
                !p.isDeleted &&
                !p.isBuiltIn &&
                p.name == name &&
                !consumed.contains(p.id),
          )
          .firstOrNull;
    }
    if (!isV2 && existing == null) {
      final liveClaim = rows.any(
        (p) => !p.isDeleted && p.syncId != null && p.name == name,
      );
      final suppressed =
          !liveClaim &&
          rows.any(
            (p) =>
                p.isDeleted &&
                p.name.isNotEmpty &&
                p.name == name &&
                (parsedTime == null || !time.isAfter(p.updatedAt.toUtc())),
          );
      if (suppressed) {
        AppLogger.instance.event(
          LogEvents.settingsSystemPromptImportTrace,
          fields: {'phase': LogValue.token('legacy_tombstone_skipped')},
        );
        return;
      }
    }
    if (existing != null) consumed.add(existing.id);
    final syncId = remoteId ?? existing?.syncId ?? const Uuid().v4();
    // Identity adoption follows the winning state as well. Unconditionally
    // swapping ids on a losing fallback would make two devices swap forever.
    final localSeed = existing != null && _isUneditedSeed(existing);
    final remoteSeed =
        key != null && !deleted && revision == 0 && _isSeedContent(entry);
    // A seed on either side has no authority over a user's saved state.
    if (remoteSeed) return;
    var comparison = existing == null
        ? 1
        : _comparePromptState(time, revision, deleted, syncId, existing);
    if (comparison == 0 && existing != null) {
      comparison = _comparePromptPayload(entry, deleted, existing);
    }
    if (existing != null && !localSeed && comparison < 0) {
      await (_db.update(
        _db.systemPrompts,
      )..where((p) => p.id.equals(existing!.id))).write(
        SystemPromptsCompanion(
          syncId: Value(existing.syncId ?? syncId),
          localRevision: Value(
            existing.localRevision > revision
                ? existing.localRevision
                : revision,
          ),
          pendingSync: const Value(true),
        ),
      );
      AppLogger.instance.event(
        LogEvents.settingsSystemPromptImportTrace,
        fields: {
          'phase': LogValue.token('stale_skipped'),
          'prompt': LogValue.ref(LogRef.rowId(existing.id)),
        },
      );
      return;
    }
    // Legacy input did not carry the stable identity we will publish.
    final nextPendingSync =
        remoteId == null ||
        (existing != null && existing.localRevision > revision);
    // Every sync cycle re-pulls the whole document. A state equal in clock,
    // revision, identity and payload is already stored: rewriting it would
    // only wake every prompt watcher.
    if (existing != null &&
        comparison == 0 &&
        existing.pendingSync == nextPendingSync) {
      return;
    }
    final nextRevision = existing != null && existing.localRevision > revision
        ? existing.localRevision
        : revision;
    final createdAt =
        DateTime.tryParse(entry['createdAt'] as String? ?? '')?.toUtc() ??
        existing?.createdAt ??
        time;
    // Preserve the last known name when an older writer omitted tombstone metadata.
    final nextName = name ?? existing?.name ?? '';
    final nextContent = deleted ? existing?.content ?? '' : content!;
    final values = SystemPromptsCompanion(
      syncId: Value(syncId),
      name: Value(nextName),
      content: Value(nextContent),
      icon: deleted ? const Value.absent() : Value(entry['icon'] as String?),
      isDefault: Value(!deleted && (entry['isDefault'] as bool? ?? false)),
      defaultModelKey: deleted
          ? const Value.absent()
          : Value(entry['defaultModelKey'] as String?),
      createdAt: Value(createdAt),
      updatedAt: Value(time),
      localRevision: Value(nextRevision),
      pendingSync: Value(nextPendingSync),
      isDeleted: Value(deleted),
    );
    if (existing != null) {
      await (_db.update(
        _db.systemPrompts,
      )..where((p) => p.id.equals(existing!.id))).write(values);
    } else {
      final insertedId = await _db
          .into(_db.systemPrompts)
          .insert(
            values.copyWith(
              createdAt: Value(createdAt),
              isBuiltIn: Value(key != null),
              builtInKey: Value(key),
            ),
          );
      consumed.add(insertedId);
    }
    AppLogger.instance.event(
      LogEvents.settingsSystemPromptImportOk,
      fields: {
        'action': LogValue.token(
          deleted
              ? 'tombstone_applied'
              : existing == null
              ? 'create'
              : 'update',
        ),
      },
    );
  }
}

void _logImportDegraded(String reason) => AppLogger.instance.event(
  LogEvents.settingsSystemPromptImportDegraded,
  fields: {'reason': LogValue.token(reason)},
);

String _unusedSyncId(Set<String> taken) {
  while (true) {
    final candidate = const Uuid().v4();
    if (taken.add(candidate)) return candidate;
  }
}

/// Whether this build can merge [document]. A newer writer's document must
/// be neither merged nor overwritten by an older reader.
bool isSupportedPromptsDocument(Map<String, dynamic> document) {
  final version = document['v'];
  return version == null || (version is num && version <= 2);
}

const _stringFields = [
  'syncId',
  'name',
  'content',
  'icon',
  'builtInKey',
  'defaultModelKey',
  'updatedAt',
  'createdAt',
];

/// Well-formed entries of one collection; anything else is reported and
/// dropped so the rest of the document still merges.
List<Map<String, dynamic>> _promptEntries(
  Object? value, {
  void Function(String reason)? onSkip,
}) {
  if (value == null) return [];
  if (value is! List) {
    onSkip?.call('invalid_collection');
    return [];
  }
  final entries = <Map<String, dynamic>>[];
  for (final entry in value) {
    final wellFormed =
        entry is Map<String, dynamic> &&
        _stringFields.every((key) => entry[key] is String?) &&
        entry['isDefault'] is bool? &&
        entry['revision'] is int?;
    if (wellFormed) {
      entries.add(entry);
    } else {
      onSkip?.call('invalid_entry');
    }
  }
  return entries;
}

// Checking canonical fields also protects edits made by old file imports,
// which did not advance the revision.
bool _isSeedContent(Map<String, dynamic> entry) {
  final definition = builtInPromptsByKey[entry['builtInKey']];
  return definition != null &&
      entry['name'] == definition.name &&
      entry['content'] == definition.content &&
      entry['icon'] == definition.icon &&
      entry['isDefault'] != true &&
      entry['defaultModelKey'] == null;
}

bool _isUneditedSeed(SystemPrompt row) =>
    row.isBuiltIn &&
    !row.isDeleted &&
    !row.pendingSync &&
    row.localRevision == 0 &&
    _isSeedContent({
      'builtInKey': row.builtInKey,
      'name': row.name,
      'content': row.content,
      'icon': row.icon,
      'isDefault': row.isDefault,
      'defaultModelKey': row.defaultModelKey,
    });

/// Canonical wire content for comparing committed state with the cloud.
/// Envelope timestamps and unedited installation seeds are not user changes.
Map<String, dynamic> canonicalizePromptsDocument(
  Map<String, dynamic> document,
) {
  List<Map<String, dynamic>> collection(String key) {
    final entries = _promptEntries(document[key]);
    if (key == 'builtInStates') {
      entries.removeWhere(
        (entry) => (entry['revision'] ?? 0) == 0 && _isSeedContent(entry),
      );
    }
    entries.sort(
      (a, b) => (a['syncId'] as String? ?? '').compareTo(
        b['syncId'] as String? ?? '',
      ),
    );
    return entries.map((entry) {
      final keys = entry.keys.toList()..sort();
      return <String, dynamic>{for (final key in keys) key: entry[key]};
    }).toList();
  }

  return {
    'v': document['v'] ?? 1,
    'prompts': collection('prompts'),
    'tombstones': collection('tombstones'),
    'builtInStates': collection('builtInStates'),
  };
}
