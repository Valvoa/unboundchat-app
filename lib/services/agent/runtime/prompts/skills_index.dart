// SPDX-License-Identifier: MIT
/// The `## Skills` index block of the system prompt.
///
/// Hermes: agent/prompt_builder.py `_render_skills_index`. The skills-core
/// lane owns discovery, visibility rules and the 57-character description
/// cut; this renderer only formats the lines it is given, so the two stay
/// decoupled.
library;

/// One skill as it appears in the prompt index.
///
/// [description] is already prompt-length (Hermes cuts it to 57 characters
/// plus "..." when it exceeds 60). [categoryDescription] comes from the
/// category's DESCRIPTION.md; the first non-empty one per category wins.
final class SkillIndexLine {
  const SkillIndexLine({
    required this.category,
    required this.name,
    required this.description,
    this.categoryDescription,
  });

  final String category;
  final String? categoryDescription;
  final String name;
  final String description;
}

/// Hermes: agent/oneshot_footprint.py `ONESHOT_SKILLS_LOAD_GUIDANCE`.
///
/// Heading used instead of the full block for single-query runs, where no
/// later session could reuse a new or edited skill.
const String oneShotSkillsLoadGuidance =
    '## Skills\n'
    'Scan the skills below and load one with skill_view(name) only when it '
    "carries domain knowledge you lack for THIS task (an API, a tool's "
    "commands, a project's conventions). Do not load general process skills "
    '(testing, debugging, review methodology) for work you already know how '
    'to do, and do not create or edit skills: this is a one-shot run with no '
    'later session to reuse them.\n';

/// Hermes: agent/prompt_builder.py `_render_skills_index` (the demotion note).
const String skillsNamesOnlyNote =
    '\n(Categories marked [names only] are outside the current coding '
    'context, so their descriptions are omitted — the skills work normally '
    'and load with skill_view(name) as usual.)';

/// Renders the `## Skills` block, or an empty string when [lines] is empty.
///
/// Hermes: agent/prompt_builder.py `_render_skills_index`.
///
/// Adapted: Hermes tells the model to load a skill "even if you think you
/// could handle the task with basic tools like web_search or terminal". There
/// is no local terminal here, so the basic tools are "web_search or
/// execute_code", or just "execute_code" when [availableTools] is known and
/// lacks `web_search` (Hermes drops the dangling web_search name the same
/// way).
///
/// Categories whose first path segment is in [compactCategories] collapse to
/// one names-only line; nothing is ever dropped. Within a category entries
/// sort by name and the first entry for a name wins.
String renderSkillsIndex(
  Iterable<SkillIndexLine> lines, {
  Set<String>? availableTools,
  Set<String> compactCategories = const {},
  bool oneShot = false,
}) {
  final byCategory = <String, List<SkillIndexLine>>{};
  final categoryDescriptions = <String, String>{};
  for (final line in lines) {
    byCategory.putIfAbsent(line.category, () => []).add(line);
    final description = line.categoryDescription?.trim() ?? '';
    if (description.isNotEmpty) {
      categoryDescriptions.putIfAbsent(line.category, () => description);
    }
  }
  if (byCategory.isEmpty) return '';

  final demoted = {
    for (final category in byCategory.keys)
      if (compactCategories.contains(category.split('/').first)) category,
  };
  final hiddenNote = demoted.isEmpty ? '' : skillsNamesOnlyNote;
  final basicTools =
      availableTools != null && !availableTools.contains('web_search')
      ? 'execute_code'
      : 'web_search or execute_code';

  final indexLines = <String>[];
  final categories = byCategory.keys.toList()..sort();
  for (final category in categories) {
    final entries = byCategory[category]!;
    if (demoted.contains(category)) {
      final names = {for (final entry in entries) entry.name}.toList()..sort();
      indexLines.add('  $category [names only]: ${names.join(', ')}');
      continue;
    }
    final categoryDescription = categoryDescriptions[category] ?? '';
    indexLines.add(
      categoryDescription.isEmpty
          ? '  $category:'
          : '  $category: $categoryDescription',
    );
    // Python's sort is stable; the index tie-break keeps "first entry per
    // name wins" identical to Hermes because Dart's List.sort is not stable.
    final ordered =
        [for (var i = 0; i < entries.length; i++) (index: i, line: entries[i])]
          ..sort((a, b) {
            final byName = a.line.name.compareTo(b.line.name);
            return byName != 0 ? byName : a.index.compareTo(b.index);
          });
    final seen = <String>{};
    for (final entry in ordered) {
      if (!seen.add(entry.line.name)) continue;
      final description = entry.line.description;
      indexLines.add(
        description.isEmpty
            ? '    - ${entry.line.name}'
            : '    - ${entry.line.name}: $description',
      );
    }
  }

  final index = indexLines.join('\n');
  if (oneShot) {
    return '$oneShotSkillsLoadGuidance'
        '\n<available_skills>\n$index\n</available_skills>'
        '$hiddenNote';
  }
  return '## Skills\n'
      'Before replying, scan the skills below. If a skill matches or is even '
      'partially relevant to your task, you MUST load it with skill_view(name) '
      'and follow its instructions. Err on the side of loading — it is always '
      "better to have context you don't need than to miss critical steps, "
      'pitfalls, or established workflows. Skills contain specialized '
      'knowledge — API endpoints, tool-specific commands, and proven '
      'workflows that outperform general-purpose approaches. Load the skill '
      'even if you think you could handle the task with basic tools like '
      '$basicTools. Skills also encode the user\'s preferred approach, '
      'conventions, and quality standards for tasks like code review, '
      'planning, and testing — load them even for tasks you already know how '
      'to do, because the skill defines how it should be done here.\n'
      "If a skill has issues, fix it with skill_manage(action='patch').\n"
      'After difficult/iterative tasks, offer to save as a skill. If a skill '
      'you loaded was missing steps, had wrong commands, or needed pitfalls '
      'you discovered, update it before finishing.\n'
      '\n'
      '<available_skills>\n'
      '$index\n'
      '</available_skills>\n'
      '\n'
      'Only proceed without loading a skill if genuinely none are relevant to '
      'the task.'
      '$hiddenNote';
}
