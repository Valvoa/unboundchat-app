// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'skill_fuzzy_patch.dart';
import 'skill_model.dart';
import 'skill_operation.dart';

abstract interface class SkillStoreView {
  SkillPackage? getPackage(String name);
  Iterable<String> listNames();
}

enum SkillActor { foregroundAgent, backgroundReview, curator, user }

/// Owned by one session or review. A hash makes a read of old bytes unusable.
class SkillReadLedger {
  final Map<String, String> _reads = {};

  void record(String name, String filePath, String content) {
    _reads['$name\x00$filePath'] = _hash(content);
  }

  bool hasCurrentRead(String name, String filePath, String content) =>
      _reads['$name\x00$filePath'] == _hash(content);

  void clear() => _reads.clear();

  String _hash(String content) =>
      sha256.convert(utf8.encode(content)).toString();
}

class SkillMutation {
  const SkillMutation(this.name, this.package);
  final String name;
  final SkillPackage? package;
}

class SkillBatchResult {
  const SkillBatchResult({
    required this.mutations,
    this.error,
    this.failedIndex,
  });
  final List<SkillMutation> mutations;
  final String? error;
  final int? failedIndex;
  bool get success => error == null;
}

class SkillBatchPlanner {
  SkillBatchResult apply(
    List<SkillOperation> operations, {
    required SkillStoreView store,
    required SkillReadLedger ledger,
    required SkillActor actor,
    bool userRequested = false,
    DateTime? now,
  }) {
    final timestamp = now ?? DateTime.now().toUtc();
    if (operations.isEmpty) {
      return _fail(-1, 'operations must be a non-empty array.');
    }
    if (operations.length > 20) {
      return _fail(-1, 'operations exceeds 20 items.');
    }
    if (operations.any((op) => op is SkillDelete) && operations.length != 1) {
      return _fail(-1, 'delete must be the sole operation in a batch.');
    }
    final staged = <String, SkillPackage?>{};
    final touched = <String>{};
    final readApproved = <String>{};
    final touchedFiles = <String>{};
    for (var i = 0; i < operations.length; i++) {
      final op = operations[i];
      final name = op.name;
      if (!isValidSkillName(name)) {
        return _fail(
          i,
          'Invalid skill name \'$name\'. Use lowercase letters, numbers, hyphens, and underscores (max 64).',
        );
      }
      final original = store.getPackage(name);
      final skill = staged.containsKey(name) ? staged[name] : original;
      if (op is SkillCreate && touched.contains(name)) {
        return _fail(
          i,
          "create for '$name' must precede that skill's other ops.",
        );
      }
      if (op is! SkillCreate && skill == null) {
        return _fail(
          i,
          "Skill '$name' not found. Use skills_list() to see available skills.",
        );
      }
      if (op is! SkillCreate && original != null) {
        final protection = _protection(
          name,
          original,
          actor,
          op,
          userRequested,
        );
        if (protection != null) return _fail(i, protection);
      }
      final path = switch (op) {
        SkillPatchReplace(:final filePath) => filePath ?? 'SKILL.md',
        SkillWriteFile(:final filePath) => filePath,
        SkillRemoveFile(:final filePath) => filePath,
        _ => 'SKILL.md',
      };
      if (path != 'SKILL.md' || op is SkillWriteFile || op is SkillRemoveFile) {
        final pathError = validateSkillFilePath(path);
        if (pathError != null) return _fail(i, pathError);
      }
      final key = '$name\x00$path';
      final isDestructive =
          op is SkillCreate ||
          op is SkillPatchRewrite ||
          op is SkillWriteFile ||
          op is SkillRemoveFile;
      if (isDestructive && touchedFiles.contains(key)) {
        return _fail(
          i,
          "$path of skill '$name' was already touched in this batch; this operation would discard earlier work.",
        );
      }
      touchedFiles.add(key);
      try {
        if (op is SkillCreate) {
          if (skill != null) {
            return _fail(i, "A skill named '$name' already exists.");
          }
          if (op.category != null && !isValidSkillName(op.category!)) {
            return _fail(
              i,
              "Invalid category '${op.category}'. Categories must be a single directory name.",
            );
          }
          final created = SkillPackage.fromSkillMd(
            op.content,
            category: op.category,
            provenance:
                actor == SkillActor.backgroundReview ||
                    actor == SkillActor.curator
                ? SkillProvenance.agent
                : SkillProvenance.user,
          );
          if (created.name != name) {
            return _fail(
              i,
              'SKILL.md name must match the requested skill name.',
            );
          }
          staged[name] = created.copyWith(
            createdAt: timestamp,
            updatedAt: timestamp,
          );
        } else if (op is SkillPatchReplace) {
          final current = path == 'SKILL.md'
              ? skill!.toSkillMd()
              : skill!.files[path]?.content;
          if (current == null) return _fail(i, 'File not found: $path');
          final guard = _readGuard(
            name,
            path,
            current,
            original,
            ledger,
            readApproved,
          );
          if (guard != null) return _fail(i, guard);
          final patch = fuzzySkillPatch(
            current,
            op.oldString,
            op.newString,
            replaceAll: op.replaceAll,
            maxContentLength: 100000,
          );
          if (patch.error != null) return _fail(i, patch.error!);
          staged[name] = _updated(
            skill,
            path,
            patch.content,
          ).markPatched(timestamp);
          readApproved.add(key);
        } else if (op is SkillPatchRewrite) {
          final current = skill!.toSkillMd();
          final guard = _readGuard(
            name,
            path,
            current,
            original,
            ledger,
            readApproved,
          );
          if (guard != null) return _fail(i, guard);
          staged[name] = skill.withSkillMd(op.content).markPatched(timestamp);
          readApproved.add(key);
        } else if (op is SkillWriteFile) {
          final current = skill!.files[path]?.content;
          if (current != null) {
            final guard = _readGuard(
              name,
              path,
              current,
              original,
              ledger,
              readApproved,
            );
            if (guard != null) return _fail(i, guard);
          }
          staged[name] = _updated(
            skill,
            path,
            op.fileContent,
          ).markPatched(timestamp);
        } else if (op is SkillRemoveFile) {
          final current = skill!.files[path]?.content;
          if (current == null) {
            return _fail(i, "File '$path' not found in skill '$name'.");
          }
          final guard = _readGuard(
            name,
            path,
            current,
            original,
            ledger,
            readApproved,
          );
          if (guard != null) return _fail(i, guard);
          final files = Map<String, SkillFile>.of(skill.files)..remove(path);
          staged[name] = skill.copyWith(files: files).markPatched(timestamp);
        } else if (op is SkillDelete) {
          if (skill!.pinned) {
            return _fail(
              i,
              "Skill '$name' is pinned and cannot be deleted by skill_manage.",
            );
          }
          if (actor == SkillActor.backgroundReview ||
              actor == SkillActor.curator) {
            final into = op.absorbedInto?.trim();
            if (into == null || into.isEmpty) {
              return _fail(
                i,
                "Refusing background curator delete of skill '$name': the consolidation pass may only archive a skill it has absorbed into an umbrella. Pass absorbed_into=<umbrella>.",
              );
            }
            if (into == name || store.getPackage(into) == null) {
              return _fail(
                i,
                "absorbed_into='$into' does not exist. Create or patch the umbrella skill first, then retry the delete.",
              );
            }
            staged[name] = skill.copyWith(state: SkillState.archived);
          } else {
            staged[name] = null;
          }
        }
        // log-hygiene: ignore parse error is returned to the model in SkillBatchResult.error.
      } on FormatException catch (error) {
        return _fail(i, error.message);
      }
      touched.add(name);
    }
    return SkillBatchResult(
      mutations: [
        for (final entry in staged.entries)
          SkillMutation(entry.key, entry.value),
      ],
    );
  }

  SkillBatchResult _fail(int index, String message) => SkillBatchResult(
    mutations: const [],
    failedIndex: index,
    error: index < 0
        ? message
        : 'operations[$index] failed: $message — batch aborted, all touched skills rolled back.',
  );

  String? _protection(
    String name,
    SkillPackage skill,
    SkillActor actor,
    SkillOperation op,
    bool userRequested,
  ) {
    if (actor == SkillActor.user) return null;
    if (actor == SkillActor.foregroundAgent) {
      if (skill.provenance == SkillProvenance.user && !userRequested) {
        return "Refusing foreground agent edit for user-owned skill '$name': ask the user before changing it.";
      }
      return null;
    }
    final action = switch (op) {
      SkillPatchReplace() || SkillPatchRewrite() => 'patch',
      SkillWriteFile() => 'write_file',
      SkillRemoveFile() => 'remove_file',
      SkillDelete() => 'delete',
      _ => 'create',
    };
    final prefix = 'Refusing background curator $action for';
    if (skill.pinned) {
      return "$prefix pinned skill '$name': pinned skills are off-limits to autonomous maintenance.";
    }
    if (skill.provenance == SkillProvenance.bundled) {
      return "$prefix bundled skill '$name'.";
    }
    if (skill.provenance == SkillProvenance.imported) {
      return "$prefix imported skill '$name'.";
    }
    if (skill.provenance == SkillProvenance.user) {
      return "$prefix skill '$name': the skill is not curator-managed. User-owned skills are off-limits to autonomous curation.";
    }
    return null;
  }

  String? _readGuard(
    String name,
    String path,
    String content,
    SkillPackage? original,
    SkillReadLedger ledger,
    Set<String> approved,
  ) {
    if (original == null ||
        approved.contains('$name\x00$path') ||
        (path != 'SKILL.md' && !original.files.containsKey(path))) {
      return null;
    }
    if (ledger.hasCurrentRead(name, path, content)) return null;
    return "Refusing write for skill '$name': the current $path content has not been loaded in this session. Call skill_view(name) for SKILL.md, or skill_view(name, file_path=...) for a supporting file, then retry the write using the content just returned.";
  }

  SkillPackage _updated(SkillPackage skill, String path, String content) {
    if (content.length > 100000) {
      throw FormatException('$path content exceeds the skill file size limit.');
    }
    if (path == 'SKILL.md') return skill.withSkillMd(content);
    final files = Map<String, SkillFile>.of(skill.files);
    files[path] = SkillFile(content: content, kind: kindForPath(path));
    return skill.copyWith(files: files);
  }
}
