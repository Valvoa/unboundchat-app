// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/tool_schemas/hermes_tool_schemas.dart';

/// The tools this lane may advertise (Agent runtime v2 plan).
const _laneTools = {
  'todo_list',
  'clarify',
  'memory',
  'session_search',
  'skills_list',
  'skill_view',
  'skill_manage',
  'delegate_task',
  'execute_code',
  'cronjob',
  'web_search',
  'web_extract',
  'browser_navigate',
  'browser_snapshot',
  'browser_click',
  'browser_type',
  'browser_press',
  'browser_scroll',
  'browser_back',
  'browser_vision',
  'browser_console',
  'browser_dialog',
  'browser_tabs',
  'browser_upload',
  'browser_wait',
  'browser_check',
  'browser_select',
  'browser_dropdown_options',
  'browser_forward',
  'browser_reload',
  'browser_close',
  'browser_search',
  'browser_find',
  'browser_extract',
  'browser_checkpoint',
  'browser_get_images',
  'read_file',
  'write_file',
  'patch',
  'search_files',
  'vision_analyze',
  'image_generate',
  'text_to_speech',
  'transcribe_audio',
  'send_notification',
  'reminder',
  'tasks',
  'terminal',
  'process',
};

/// Hermes tools that are deliberately not ported; no description may send
/// the model to them.
const _unportedHermesTools = [
  'browser_cdp',
  'browser_exec',
  'video_analyze',
  'send_message',
  'cronjob_manage',
  'process_manage',
  'kanban_',
  'computer_use',
  'read_window_below',
  'mixture_of_agents',
];

/// Every schema variant a session can produce.
List<Map<String, dynamic>> _allVariants() => [
  ...hermesToolSchemas.values,
  buildDelegateTaskSchema(backgroundDelivery: true, maxConcurrentChildren: 8),
  buildExecuteCodeSchema(
    enabledSandboxTools: {...defaultExecuteCodeSandboxTools, 'terminal'},
  ),
  buildExecuteCodeSchema(enabledSandboxTools: const {}),
  buildImageGenerateSchema(
    canEdit: true,
    maxReferenceImages: 4,
    supportsUpscale: true,
  ),
];

/// Recursively checks the JSON-schema subset providers accept.
void _checkSchema(Object? node, String path) {
  expect(node, isA<Map<String, dynamic>>(), reason: path);
  final schema = node! as Map<String, dynamic>;
  final anyOf = schema['anyOf'];
  if (anyOf != null) {
    expect(anyOf, isA<List<dynamic>>(), reason: '$path.anyOf');
    expect(anyOf as List, isNotEmpty, reason: '$path.anyOf');
    for (var i = 0; i < anyOf.length; i++) {
      _checkSchema(anyOf[i], '$path.anyOf[$i]');
    }
    return;
  }
  final type = schema['type'];
  expect(
    type,
    isIn(['object', 'array', 'string', 'integer', 'number', 'boolean']),
    reason: '$path.type',
  );
  final enumValues = schema['enum'];
  if (enumValues != null) {
    expect(enumValues as List, isNotEmpty, reason: '$path.enum');
  }
  final description = schema['description'];
  if (description != null) {
    expect((description as String).trim(), isNotEmpty, reason: path);
  }
  if (type == 'object') {
    final properties = schema['properties'] as Map<String, dynamic>? ?? {};
    final required = (schema['required'] as List? ?? const []).cast<String>();
    expect(
      properties.keys.toSet().containsAll(required),
      isTrue,
      reason: '$path.required $required ⊄ properties',
    );
    expect(required.toSet(), hasLength(required.length), reason: path);
    for (final entry in properties.entries) {
      _checkSchema(entry.value, '$path.${entry.key}');
    }
  }
  if (type == 'array') {
    expect(schema['items'], isNotNull, reason: '$path.items');
    _checkSchema(schema['items'], '$path.items');
  }
}

/// Every string in [node], recursively.
Iterable<String> _strings(Object? node) sync* {
  if (node is String) {
    yield node;
  } else if (node is Map) {
    for (final entry in node.entries) {
      yield '${entry.key}';
      yield* _strings(entry.value);
    }
  } else if (node is List) {
    for (final value in node) {
      yield* _strings(value);
    }
  }
}

void main() {
  test(
    'upload accepts one workspace path and explicit approval identifiers',
    () {
      final schema = hermesToolSchemas['browser_upload']!;
      final parameters = schema['parameters'] as Map;
      final properties = parameters['properties'] as Map;
      expect(parameters['required'], ['ref', 'path']);
      expect(properties, containsPair('path', isA<Map>()));
      expect(properties, contains('draft_id'));
      expect(properties, contains('confirmation_token'));
      expect(properties, isNot(contains('bytes')));
      expect(properties, isNot(contains('files')));
      expect(schema['description'], contains('before selection'));
    },
  );
  test('the registry covers exactly the lane tool list', () {
    expect(hermesToolSchemas.keys.toSet(), _laneTools);
    expect(hermesToolNames.toSet(), _laneTools);
    for (final name in _laneTools) {
      expect(toolsetOf(name), isNotNull, reason: name);
      expect(hermesToolSchemas[name]!['name'], name);
    }
    expect(toolsetOf('mcp__github__search'), isNull);
    expect(toolsetOf('terminal'), HermesToolset.terminal);
    expect(toolsetOf('skill_manage'), HermesToolset.memorySkills);
    expect(toolsetOf('reminder'), HermesToolset.device);
  });

  test('every schema is function-shaped, valid and JSON-encodable', () {
    for (final schema in _allVariants()) {
      final name = schema['name'] as String;
      expect(_laneTools, contains(name));
      expect(schema.keys.toSet(), {'name', 'description', 'parameters'});
      expect((schema['description'] as String).trim(), isNotEmpty);
      expect((schema['parameters'] as Map)['type'], 'object', reason: name);
      _checkSchema(schema['parameters'], name);
      expect(() => jsonEncode(schema), returnsNormally, reason: name);
    }
  });

  test('no description leaks Hermes, its CLI, its home dir or Python', () {
    final leak = RegExp(r'hermes|python|HERMES_HOME', caseSensitive: false);
    for (final schema in _allVariants()) {
      for (final text in _strings(schema)) {
        expect(
          leak.hasMatch(text),
          isFalse,
          reason: '${schema['name']}: $text',
        );
        for (final tool in _unportedHermesTools) {
          expect(text, isNot(contains(tool)), reason: '${schema['name']}');
        }
      }
    }
  });

  test('native search exposes the approved explicit provider contract', () {
    final properties =
        (webSearchToolSchema['parameters'] as Map)['properties'] as Map;
    final backend = properties['backend'] as Map;
    final fallback = properties['fallback_backend'] as Map;
    expect(backend['default'], 'exa_mcp');
    expect(backend['enum'], [
      'duckduckgo_lite',
      'bing_rss',
      'exa_mcp',
      'parallel_mcp',
    ]);
    expect(fallback['enum'], ['exa_mcp', 'parallel_mcp']);
    expect((properties['query'] as Map)['maxLength'], 2000);
    expect((properties['limit'] as Map)['maximum'], 10);
    final description = webSearchToolSchema['description'] as String;
    expect(description, contains('metadata, not verified page content'));
    expect(description, contains('No other provider is selected implicitly'));
  });

  group('verbatim Hermes descriptions', () {
    // Copied from Hermes tools/*.py.
    test('memory, todo_list, skills_list, browser_scroll', () {
      expect(
        memoryToolSchema['description'],
        startsWith(
          'Save durable facts to persistent memory that survive across '
          'sessions. Memory is injected into every future turn, so keep '
          'entries compact and high-signal.\n\n'
          "HOW: make ALL your changes in ONE call via an 'operations' array",
        ),
      );
      expect(
        todoListToolSchema['description'],
        'Track a task list for multi-step work (3+ steps). Use for complex '
        'tasks with 3+ steps or when the user provides multiple tasks. '
        "For 'all N items' tasks, enumerate every instance as its own "
        'checklist item so none are silently dropped. Call with no '
        'parameters to read the current list.\n'
        'List order is priority. Only ONE item in_progress at a time. Break '
        'large phases into subtasks via parent. Mark an item completed only '
        'after the work is verified done, never based on intent. If '
        'something fails, cancel it and add a revised item. Always returns '
        'the full current list.',
      );
      expect(
        skillsListToolSchema['description'],
        'List available skills (name + description). Use skill_view(name) '
        'to load full content.',
      );
      expect(
        browserScrollToolSchema['description'],
        'Scroll the page in a direction. Use this to reveal more content '
        'that may be below or above the current viewport. Requires '
        'browser_navigate to be called first.',
      );
    });

    test('skill_manage keeps the per-action op shapes', () {
      final ops =
          ((skillManageToolSchema['parameters'] as Map)['properties']
                  as Map)['operations']
              as Map;
      final branches = (ops['items'] as Map)['anyOf'] as List;
      final actions = [
        for (final branch in branches)
          (((branch as Map)['properties'] as Map)['action'] as Map)['enum'][0],
      ];
      expect(actions, [
        'create',
        'patch',
        'patch',
        'write_file',
        'remove_file',
        'delete',
      ]);
      for (final branch in branches) {
        expect((branch as Map)['additionalProperties'], isFalse);
      }
      expect(
        skillManageToolSchema['description'],
        contains(
          "Keep the description's first 57 chars a self-contained trigger: "
          "'Use when <trigger>. <one-line behavior>.'",
        ),
      );
    });
  });

  group('builders', () {
    test('execute_code lists only enabled tools, JavaScript style', () {
      final base = buildExecuteCodeSchema();
      final description = base['description'] as String;
      expect(description, contains('tools.web_search({query, limit = 5})'));
      expect(description, isNot(contains('tools.terminal')));
      expect(description, contains('Only printed output (console.log)'));
      expect(description, contains('30-second default cell timeout'));
      expect(description, contains('clamped to 5–300 seconds'));
      expect(description, contains('time spent in tool calls'));
      expect(description, contains('approval waits pause it'));
      expect(
        description,
        contains('including waits, is capped at 300 seconds'),
      );
      expect(description, isNot(contains('5-minute')));
      final parameters = base['parameters'] as Map;
      final properties = parameters['properties'] as Map;
      expect((properties['timeout_seconds'] as Map)['type'], 'integer');
      final withTerminal =
          buildExecuteCodeSchema(
                enabledSandboxTools: {'terminal', 'read_file', 'bogus'},
              )['description']
              as String;
      expect(withTerminal, contains('tools.terminal({command'));
      expect(withTerminal, isNot(contains('bogus')));
      expect(
        withTerminal.indexOf('tools.read_file'),
        lessThan(withTerminal.indexOf('tools.terminal')),
      );
      final code =
          ((base['parameters'] as Map)['properties'] as Map)['code'] as Map;
      expect(code['description'], contains('await tools.web_search({...})'));
      expect(
        buildExecuteCodeSchema(helpersNote: 'CSV helpers.')['description'],
        endsWith('\n\nCSV helpers.'),
      );
    });

    test('delegate_task joined by default, controls only in background', () {
      final joined = buildDelegateTaskSchema();
      final joinedProps = (joined['parameters'] as Map)['properties'] as Map;
      expect(joinedProps.keys, ['tasks']);
      expect((joined['parameters'] as Map)['required'], ['tasks']);
      expect(
        (joinedProps['tasks'] as Map)['description'],
        contains('up to 3 in parallel'),
      );
      final background = buildDelegateTaskSchema(backgroundDelivery: true);
      final backgroundProps =
          (background['parameters'] as Map)['properties'] as Map;
      expect(
        backgroundProps.keys,
        containsAll(['tasks', 'action', 'subagent_id', 'message']),
      );
      expect(background['description'], contains('END YOUR TURN'));
      expect(joined['description'], isNot(contains('END YOUR TURN')));
    });

    test('image_generate advertises edit inputs only when supported', () {
      final textOnly = buildImageGenerateSchema();
      expect(
        textOnly['description'],
        contains('(text-to-image only — the active model cannot edit'),
      );
      expect(((textOnly['parameters'] as Map)['properties'] as Map).keys, [
        'prompt',
        'aspect_ratio',
      ]);
      final editing = buildImageGenerateSchema(
        canEdit: true,
        maxReferenceImages: 3,
      );
      expect(((editing['parameters'] as Map)['properties'] as Map).keys, [
        'prompt',
        'aspect_ratio',
        'image_url',
        'reference_image_urls',
      ]);
    });
  });

  test('terminal and process target a granted computer', () {
    for (final schema in [terminalToolSchema, processToolSchema]) {
      final props = (schema['parameters'] as Map)['properties'] as Map;
      expect(props.keys, contains('target'));
      expect(
        (schema['parameters'] as Map)['required'],
        isNot(contains('target')),
      );
    }
    expect(terminalToolSchema['description'], contains('NOT on this device'));
    final actions =
        (((processToolSchema['parameters'] as Map)['properties']
                    as Map)['action']
                as Map)['enum']
            as List;
    expect(actions, ['list', 'poll', 'log', 'wait', 'kill']);
  });

  test('process describes byte pages, not lines or full output', () {
    final props = (processToolSchema['parameters'] as Map)['properties'] as Map;
    final offset = props['offset'] as Map;
    final limit = props['limit'] as Map;
    expect(offset['description'], contains('byte'));
    expect(offset['description'], isNot(contains('line')));
    expect(limit['description'], contains('byte'));
    expect(limit['minimum'], 1);
    expect(limit['maximum'], 65536);
    expect(processToolSchema['description'], isNot(contains('full output')));
    expect(processToolSchema['description'], isNot(contains('new output')));
  });

  test('tasks uses a Hermes-style operations batch', () {
    final ops =
        ((tasksToolSchema['parameters'] as Map)['properties']
                as Map)['operations']
            as Map;
    final actions = [
      for (final branch in (ops['items'] as Map)['anyOf'] as List)
        (((branch as Map)['properties'] as Map)['action'] as Map)['enum'][0],
    ];
    expect(actions, ['create', 'update', 'complete', 'delete', 'list']);
  });
}
