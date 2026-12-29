// SPDX-License-Identifier: MIT
import 'package:shared_preferences/shared_preferences.dart';

import '../../../../features/agent/data/repositories/agent_skill_store_repository.dart';
import '../../../../features/agent/domain/runtime/learning_receipt.dart';
import '../../../../features/agent/domain/skills/skill_model.dart';
import '../../../../features/agent/domain/skills/skill_batch_planner.dart';
import 'review_receipts.dart';

/// Hermes `DEFAULT_INTERVAL_HOURS` (agent/curator.py): at most weekly.
const curatorInterval = Duration(days: 7);

/// Hermes `DEFAULT_MIN_IDLE_HOURS`.
const curatorMinIdle = Duration(hours: 2);

/// Hermes `DEFAULT_STALE_AFTER_DAYS`.
const curatorStaleAfter = Duration(days: 14);

/// Hermes `DEFAULT_ARCHIVE_AFTER_DAYS`.
const curatorArchiveAfter = Duration(days: 30);

/// Where the curator remembers its last pass (per local-data identity).
abstract interface class CuratorScheduleStore {
  Future<DateTime?> lastRunAt();
  Future<void> setLastRunAt(DateTime at);
}

/// SharedPreferences-backed schedule, keyed by the caller per identity.
class SharedPreferencesCuratorScheduleStore implements CuratorScheduleStore {
  SharedPreferencesCuratorScheduleStore(this._prefs, this._key);

  /// The preference key used when the caller has no identity-scoped key.
  static const storageKey = 'agent_runtime_last_curator_run_at_v1';

  final Future<SharedPreferences> Function() _prefs;
  final String _key;

  @override
  Future<DateTime?> lastRunAt() async {
    final raw = (await _prefs()).getString(_key);
    return raw == null ? null : DateTime.tryParse(raw);
  }

  @override
  Future<void> setLastRunAt(DateTime at) async {
    await (await _prefs()).setString(_key, at.toUtc().toIso8601String());
  }
}

/// Whether a curator pass may start now (Hermes `should_run_now` plus the
/// caller-side idle check of `maybe_run_curator`).
enum CuratorGate { run, seeded, notDue, notIdle }

/// Hermes `should_run_now` + idle gating. The first observation only seeds
/// the clock, so a fresh install never mutates the library on its first tick.
Future<CuratorGate> curatorGate({
  required CuratorScheduleStore store,
  required DateTime now,
  required DateTime? lastLiveTurnAt,
}) async {
  final last = await store.lastRunAt();
  if (last == null) {
    await store.setLastRunAt(now);
    return CuratorGate.seeded;
  }
  if (now.difference(last) < curatorInterval) return CuratorGate.notDue;
  if (lastLiveTurnAt != null &&
      now.difference(lastLiveTurnAt) < curatorMinIdle) {
    return CuratorGate.notIdle;
  }
  return CuratorGate.run;
}

/// Counts of one deterministic pass, as Hermes reports them.
class CuratorCounts {
  const CuratorCounts({
    required this.checked,
    required this.markedStale,
    required this.archived,
    required this.reactivated,
    required this.actions,
  });
  final int checked;
  final int markedStale;
  final int archived;
  final int reactivated;
  final List<LearningAction> actions;
}

/// Newest use/view/patch timestamp; creation is excluded so a never-active
/// skill stays distinguishable (Hermes `latest_activity_at`).
DateTime? latestSkillActivity(SkillPackage skill) {
  DateTime? latest;
  for (final stamp in [
    skill.lastUsedAt,
    skill.lastViewedAt,
    skill.lastPatchedAt,
  ]) {
    if (stamp != null && (latest == null || stamp.isAfter(latest))) {
      latest = stamp;
    }
  }
  return latest;
}

/// Hermes `apply_automatic_transitions`: agent-created (curator-managed)
/// skills move active → stale after 14 idle days and → archived after 30.
/// Pinned and cron-referenced skills are never touched, stale skills that
/// were used again are reactivated, and nothing is ever deleted — archive is
/// the most destructive step and it is reversible.
Future<CuratorCounts> applyCuratorTransitions({
  required SkillRepository skills,
  required DateTime now,
  Set<String> protectedNames = const {},
}) async {
  skills = await skills.snapshotForScope();
  final staleCutoff = now.subtract(curatorStaleAfter);
  final archiveCutoff = now.subtract(curatorArchiveAfter);
  var checked = 0;
  var markedStale = 0;
  var archived = 0;
  var reactivated = 0;
  final actions = <LearningAction>[];
  for (final skill in await skills.all(includeArchived: true)) {
    if (skill.provenance != SkillProvenance.agent) continue;
    checked++;
    if (skill.pinned || protectedNames.contains(skill.name)) continue;
    final anchor = latestSkillActivity(skill) ?? skill.createdAt ?? now;
    final current = skill.state;
    // use_count == 0 is absence of evidence, not staleness.
    if (skill.useCount == 0 && anchor.isAfter(staleCutoff)) {
      if (current == SkillState.stale) {
        await skills.setState(skill.name, SkillState.active);
        reactivated++;
      }
      continue;
    }
    if (!anchor.isAfter(archiveCutoff) && current != SkillState.archived) {
      final result = await skills.commit(
        [SkillMutation(skill.name, skill.copyWith(state: SkillState.archived))],
        actor: SkillActor.curator,
        reason: 'curator',
      );
      archived++;
      actions.add(
        LearningAction(
          kind: LearningActionKind.skillArchived,
          skillName: skill.name,
          versionNumber: result.versions[skill.name],
          priorSkillState: current.name,
          label: skillActionLabel(LearningActionKind.skillArchived, skill.name),
        ),
      );
    } else if (!anchor.isAfter(staleCutoff) && current == SkillState.active) {
      final result = await skills.commit(
        [SkillMutation(skill.name, skill.copyWith(state: SkillState.stale))],
        actor: SkillActor.curator,
        reason: 'curator',
      );
      markedStale++;
      actions.add(
        LearningAction(
          kind: LearningActionKind.skillMarkedStale,
          skillName: skill.name,
          versionNumber: result.versions[skill.name],
          priorSkillState: current.name,
          label: skillActionLabel(
            LearningActionKind.skillMarkedStale,
            skill.name,
          ),
        ),
      );
    } else if (anchor.isAfter(staleCutoff) && current == SkillState.stale) {
      await skills.setState(skill.name, SkillState.active);
      reactivated++;
    }
  }
  return CuratorCounts(
    checked: checked,
    markedStale: markedStale,
    archived: archived,
    reactivated: reactivated,
    actions: actions,
  );
}

/// Hermes `_render_candidate_list`: the LLM pass sees only agent-created
/// skills; bundled, imported and user-owned skills never reach it.
String renderCuratorCandidates(
  List<SkillPackage> skills, {
  Set<String> cronReferenced = const {},
}) {
  final rows = [
    for (final skill in skills)
      if (skill.provenance == SkillProvenance.agent &&
          skill.state != SkillState.archived)
        skill,
  ]..sort((a, b) => a.name.compareTo(b.name));
  if (rows.isEmpty) return 'No agent-created skills to review.';
  return [
    'Agent-created skills (${rows.length}):\n',
    for (final skill in rows)
      '- ${skill.name}  provenance=agent  state=${skill.state.name}  '
          'pinned=${skill.pinned ? 'yes' : 'no'}  '
          'cron=${cronReferenced.contains(skill.name) ? 'yes' : 'no'}  '
          'activity=${skill.useCount + skill.viewCount + skill.patchCount}  '
          'use=${skill.useCount}  view=${skill.viewCount}  '
          'patches=${skill.patchCount}  '
          'last_activity=${latestSkillActivity(skill)?.toUtc().toIso8601String() ?? 'never'}',
  ].join('\n');
}
