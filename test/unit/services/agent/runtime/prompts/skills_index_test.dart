// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/prompts/skills_index.dart';

// Sentences copied from Hermes agent/prompt_builder.py _render_skills_index.
const _hermesLead =
    '## Skills\n'
    'Before replying, scan the skills below. If a skill matches or is even '
    'partially relevant to your task, you MUST load it with skill_view(name) '
    'and follow its instructions. Err on the side of loading — it is always '
    "better to have context you don't need than to miss critical steps, "
    'pitfalls, or established workflows.';
const _hermesTail =
    '</available_skills>\n\n'
    'Only proceed without loading a skill if genuinely none are relevant to '
    'the task.';
const _hermesPatchLine =
    "If a skill has issues, fix it with skill_manage(action='patch').\n";

void main() {
  const lines = [
    SkillIndexLine(
      category: 'research',
      categoryDescription: 'Finding and citing sources.',
      name: 'deep-research',
      description: 'Multi-step web research with cited report.',
    ),
    SkillIndexLine(
      category: 'general',
      name: 'unboundchat-agent',
      description: 'Help with UnboundChat settings and features.',
    ),
    SkillIndexLine(
      category: 'research',
      name: 'arxiv',
      description: 'Search arXiv papers by keyword, author, or ID.',
    ),
    // Same name twice: the first entry wins, like Hermes' stable sort.
    SkillIndexLine(
      category: 'research',
      name: 'arxiv',
      description: 'duplicate that must not appear',
    ),
    SkillIndexLine(category: 'coding/python', name: 'pytest', description: ''),
  ];

  test('renders the Hermes block with sorted categories and entries', () {
    final index = renderSkillsIndex(lines);
    expect(index, startsWith(_hermesLead));
    expect(index, contains(_hermesPatchLine));
    expect(index, endsWith(_hermesTail));
    expect(
      index,
      contains(
        '<available_skills>\n'
        '  coding/python:\n'
        '    - pytest\n'
        '  general:\n'
        '    - unboundchat-agent: Help with UnboundChat settings and '
        'features.\n'
        '  research: Finding and citing sources.\n'
        '    - arxiv: Search arXiv papers by keyword, author, or ID.\n'
        '    - deep-research: Multi-step web research with cited report.\n'
        '</available_skills>',
      ),
    );
    expect(index, isNot(contains('duplicate that must not appear')));
  });

  test('basic tools name execute_code instead of the terminal', () {
    expect(
      renderSkillsIndex(lines),
      contains('basic tools like web_search or execute_code. '),
    );
    expect(
      renderSkillsIndex(lines, availableTools: {'skill_view', 'web_search'}),
      contains('basic tools like web_search or execute_code. '),
    );
    expect(
      renderSkillsIndex(lines, availableTools: {'skill_view'}),
      contains('basic tools like execute_code. '),
    );
    expect(renderSkillsIndex(lines), isNot(contains('terminal')));
  });

  test('compact categories collapse to a names-only line, never dropped', () {
    final index = renderSkillsIndex(lines, compactCategories: {'coding'});
    expect(index, contains('  coding/python [names only]: pytest\n'));
    expect(
      index,
      endsWith(
        '\n(Categories marked [names only] are outside the current coding '
        'context, so their descriptions are omitted — the skills work '
        'normally and load with skill_view(name) as usual.)',
      ),
    );
  });

  test('one-shot variant and empty input', () {
    final index = renderSkillsIndex(lines, oneShot: true);
    expect(
      index,
      startsWith(
        '## Skills\nScan the skills below and load one with skill_view(name) '
        'only when it carries domain knowledge you lack for THIS task',
      ),
    );
    expect(
      index,
      contains('later session to reuse them.\n\n<available_skills>'),
    );
    expect(index, endsWith('</available_skills>'));
    expect(renderSkillsIndex(const []), isEmpty);
  });

  test('same entries in a different order render identical bytes', () {
    expect(
      renderSkillsIndex(lines.reversed.toList().reversed),
      renderSkillsIndex(lines),
    );
    final shuffled = [lines[4], lines[1], lines[0], lines[2], lines[3]];
    expect(renderSkillsIndex(shuffled), renderSkillsIndex(lines));
  });
}
