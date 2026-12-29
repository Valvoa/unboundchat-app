// SPDX-License-Identifier: MIT
import 'package:flutter/widgets.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../domain/skills/skill_batch_planner.dart';
import '../../domain/skills/skill_model.dart';
import 'runtime_hub_skills_tab.dart';

/// The localized name of a skill category. Bundled categories are
/// translated; anything else is shown humanized ("my-notes" → "My notes").
String runtimeHubCategoryLabel(AppLocalizations l10n, String? category) {
  final raw = category?.trim() ?? '';
  return switch (raw) {
    '' => l10n.runtimeHubCategoryOther,
    'autonomous-ai-agents' => l10n.runtimeHubCategoryAgents,
    'creative' => l10n.runtimeHubCategoryCreative,
    'data-science' => l10n.runtimeHubCategoryData,
    'email' => l10n.runtimeHubCategoryEmail,
    'media' => l10n.runtimeHubCategoryMedia,
    'productivity' => l10n.runtimeHubCategoryProductivity,
    'research' => l10n.runtimeHubCategoryResearch,
    'software-development' => l10n.runtimeHubCategorySoftware,
    'web' => l10n.runtimeHubCategoryWeb,
    _ => _humanize(raw),
  };
}

String _humanize(String raw) {
  final words = raw.replaceAll(RegExp(r'[-_]+'), ' ').trim();
  if (words.isEmpty) return raw;
  return words[0].toUpperCase() + words.substring(1);
}

/// Badge text for where a skill came from.
String runtimeHubProvenanceLabel(
  AppLocalizations l10n,
  SkillProvenance provenance,
) => switch (provenance) {
  SkillProvenance.bundled => l10n.runtimeHubTagBundled,
  SkillProvenance.user => l10n.runtimeHubTagYours,
  SkillProvenance.agent => l10n.runtimeHubTagLearned,
  SkillProvenance.imported => l10n.runtimeHubTagImported,
};

/// Glyph for where a skill came from.
IconData runtimeHubProvenanceIcon(SkillProvenance provenance) =>
    switch (provenance) {
      SkillProvenance.bundled => AppIcons.bookOpen,
      SkillProvenance.user => AppIcons.personOutline,
      SkillProvenance.agent => AppIcons.sparkles,
      SkillProvenance.imported => AppIcons.download,
    };

/// Badge text for a skill's lifecycle state.
String runtimeHubStateLabel(AppLocalizations l10n, SkillState state) =>
    switch (state) {
      SkillState.active => '',
      SkillState.stale => l10n.runtimeHubTagStale,
      SkillState.archived => l10n.runtimeHubTagArchived,
    };

/// Filter pill text with its count.
String runtimeHubSkillFilterLabel(
  AppLocalizations l10n,
  RuntimeHubSkillFilter filter,
  int count,
) => switch (filter) {
  RuntimeHubSkillFilter.all => l10n.runtimeHubSkillFilterAll(count),
  RuntimeHubSkillFilter.yours => l10n.runtimeHubSkillFilterYours(count),
  RuntimeHubSkillFilter.learned => l10n.runtimeHubSkillFilterLearned(count),
  RuntimeHubSkillFilter.bundled => l10n.runtimeHubSkillFilterBundled(count),
  RuntimeHubSkillFilter.imported => l10n.runtimeHubSkillFilterImported(count),
  RuntimeHubSkillFilter.archived => l10n.runtimeHubSkillFilterArchived(count),
};

/// Who saved a skill version and why, e.g. "Background review".
String runtimeHubVersionSource(
  AppLocalizations l10n,
  SkillActor actor,
  String reason,
) => switch (reason) {
  'rollback' => l10n.runtimeHubReasonRollback,
  'adopt' => l10n.runtimeHubReasonAdopt,
  'import' => l10n.runtimeHubReasonImport,
  'bundled_update' => l10n.runtimeHubReasonBundled,
  'refine' => l10n.runtimeHubReasonRefine,
  'background_review' => l10n.runtimeHubActorReview,
  _ => switch (actor) {
    SkillActor.user => l10n.runtimeHubActorYou,
    SkillActor.foregroundAgent => l10n.runtimeHubActorAgent,
    SkillActor.backgroundReview => l10n.runtimeHubActorReview,
    SkillActor.curator => l10n.runtimeHubActorCurator,
  },
};
