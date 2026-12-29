// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/tools/native_tool_call_admission.dart';
import 'native_tool_catalog_test.dart' show fixture;

void main() {
  final surface = ToolSurface(
    tools: [fixture('read_file'), fixture('write_file')],
    serverTools: const [],
    aliases: const {},
    dispatchWhitelist: {'read_file'},
  );
  Map<String, Object?> batch(List<Object?> calls) => {'calls': calls};
  Map<String, Object?> call(String name, Object? path) => {
    'name': name,
    'arguments': {'path': path},
  };
  test('native batch keeps an empty write_file content (empty file)', () {
    const catalog = HermesToolSchemaCatalog();
    final scope = ToolSurface(
      tools: [
        fixture('write_file', schema: catalog.functionSchema('write_file')),
      ],
      serverTools: const [],
      aliases: const {},
    );
    final admitted = admitNativeToolBatch(scope, {
      'calls': [
        {
          'name': 'write_file',
          'arguments': {'path': '/chat/empty.txt', 'content': ''},
        },
      ],
    }, maxDelegates: 2);
    expect(admitted.single.arguments, {
      'path': '/chat/empty.txt',
      'content': '',
    });
  });

  test('phone native batch forwards cleaned browser arguments', () {
    const catalog = HermesToolSchemaCatalog();
    final scope = ToolSurface(
      tools: [
        for (final name in ['browser_snapshot', 'browser_type', 'browser_find'])
          fixture(name, schema: catalog.functionSchema(name)),
      ],
      serverTools: const [],
      aliases: const {},
    );
    final admitted = admitNativeToolBatch(scope, {
      'calls': [
        {
          'name': 'browser_snapshot',
          'arguments': {'scope_ref': ''},
        },
        {
          'name': 'browser_type',
          'arguments': {
            'ref': 'e5',
            'text': 'Test',
            'draft_id': '',
            'confirmation_token': '',
          },
        },
        {
          'name': 'browser_find',
          'arguments': {'query': 'Test', 'name': '', 'scope_ref': ''},
        },
      ],
    }, maxDelegates: 2);
    expect(admitted.map((call) => call.arguments).toList(), [
      {},
      {'ref': 'e5', 'text': 'Test'},
      {'query': 'Test'},
    ]);
    expect(
      () => admitNativeToolBatch(scope, {
        'calls': [
          {
            'name': 'browser_type',
            'arguments': {'ref': '', 'text': 'Test'},
          },
        ],
      }, maxDelegates: 2),
      throwsFormatException,
    );
    expect(
      () => admitNativeToolBatch(scope, {
        'calls': [
          {
            'name': 'browser_type',
            'arguments': {'ref': 'e5', 'text': 'Test', 'unknown': ''},
          },
        ],
      }, maxDelegates: 2),
      throwsFormatException,
    );
  });

  test(
    'complete batch rejects invalid last entry before caller can dispatch',
    () {
      var dispatched = 0;
      expect(() {
        final calls = admitNativeToolBatch(
          surface,
          batch([call('read_file', '/chat/a'), call('read_file', 7)]),
          maxDelegates: 2,
        );
        for (final _ in calls) {
          dispatched++;
        }
      }, throwsFormatException);
      expect(dispatched, 0);
    },
  );
  test('hidden catalog retains whitelist and exact alias refusal', () {
    expect(nativeCatalogForSurface(surface).names, ['read_file']);
    for (final name in ['write_file', 'read', 'tool_call']) {
      expect(
        () => admitNativeToolBatch(
          surface,
          batch([call(name, '/chat/a')]),
          maxDelegates: 2,
        ),
        throwsFormatException,
      );
    }
  });
  test('valid input retains actual authorized spec argument semantics', () {
    final calls = admitNativeToolBatch(
      surface,
      batch([call('read_file', '/chat/a')]),
      maxDelegates: 2,
    );
    expect(calls.single.name, 'read_file');
    expect(calls.single.arguments, {'path': '/chat/a'});
  });
  test('unsupported schema refuses instead of assuming argument validity', () {
    final unsupported = fixture(
      'read_file',
      schema: {
        'type': 'function',
        'function': {
          'name': 'read_file',
          'description': 'read',
          'parameters': {'type': 'object', 'unevaluatedProperties': false},
        },
      },
    );
    final scope = ToolSurface(
      tools: [unsupported],
      serverTools: const [],
      aliases: const {},
    );
    expect(
      () => admitNativeToolBatch(
        scope,
        batch([call('read_file', '/chat/a')]),
        maxDelegates: 2,
      ),
      throwsFormatException,
    );
  });
  test('untrusted backtracking patterns refuse without running a regexp', () {
    final spec = fixture(
      'read_file',
      schema: {
        'type': 'function',
        'function': {
          'name': 'read_file',
          'description': 'read',
          'parameters': {
            'type': 'object',
            'properties': {
              'path': {'type': 'string', 'pattern': r'^(a+)+$'},
            },
            'required': ['path'],
          },
        },
      },
    );
    final scope = ToolSurface(
      tools: [spec],
      serverTools: const [],
      aliases: const {},
    );
    expect(
      () => admitNativeToolBatch(
        scope,
        batch([call('read_file', 'a' * 2000 + '!')]),
        maxDelegates: 2,
      ),
      throwsFormatException,
    );
  });
  test(
    'actual native child decoder rejects invalid last child before dispatch',
    () {
      final spec = fixture(
        'delegate_task',
        schema: {
          'type': 'function',
          'function': {
            'name': 'delegate_task',
            'description': 'delegate',
            'parameters': {
              'type': 'object',
              'properties': {
                'tasks': {
                  'type': 'array',
                  'items': {'type': 'object'},
                },
              },
            },
          },
        },
      );
      final scope = ToolSurface(
        tools: [fixture('read_file'), spec],
        serverTools: const [],
        aliases: const {},
      );
      var effects = 0;
      expect(() {
        final admitted = admitNativeToolBatch(
          scope,
          batch([
            call('read_file', '/chat/valid'),
            {
              'name': 'delegate_task',
              'arguments': {
                'tasks': [
                  {'goal': 'first'},
                  {'goal': ''},
                ],
              },
            },
          ]),
          maxDelegates: 2,
        );
        effects += admitted.length;
      }, throwsFormatException);
      expect(effects, 0);
    },
  );
  test('a round needing exactly one source is refused before any effect', () {
    const catalog = HermesToolSchemaCatalog();
    final scope = ToolSurface(
      tools: [
        fixture('read_file'),
        for (final name in ['web_extract', 'vision_analyze'])
          fixture(name, schema: catalog.functionSchema(name)),
      ],
      serverTools: const [],
      aliases: const {},
    );
    // Anthropic rejects a top-level oneOf, so these schemas no longer carry
    // the rule; admission keeps the round atomic instead.
    for (final (name, sources, invalid) in [
      (
        'web_extract',
        '"urls" or "url"',
        <Map<String, Object?>>[
          {},
          {
            'url': 'https://example.test/a',
            'urls': ['https://example.test/b'],
          },
        ],
      ),
      (
        'vision_analyze',
        '"path" or "image_url"',
        <Map<String, Object?>>[
          {'question': 'look'},
          {
            'path': '/chat/a.png',
            'image_url': 'https://example.test/a.png',
            'question': 'look',
          },
        ],
      ),
    ]) {
      for (final args in invalid) {
        var effects = 0;
        expect(
          () {
            final admitted = admitNativeToolBatch(
              scope,
              batch([
                call('read_file', '/chat/valid'),
                {'name': name, 'arguments': args},
              ]),
              maxDelegates: 1,
            );
            effects += admitted.length;
          },
          throwsA(
            isA<NativeToolArgumentException>().having(
              (error) => error.reason,
              'reason',
              'Give exactly one of $sources.',
            ),
          ),
          reason: '$name $args',
        );
        expect(effects, 0);
      }
    }
    for (final (name, args) in <(String, Map<String, Object?>)>[
      ('web_extract', {'url': 'https://example.test/a'}),
      (
        'web_extract',
        {
          'urls': ['https://example.test/a'],
        },
      ),
      ('vision_analyze', {'path': '/chat/a.png', 'question': 'look'}),
      (
        'vision_analyze',
        {'image_url': 'https://example.test/a.png', 'question': 'look'},
      ),
    ]) {
      final admitted = admitNativeToolBatch(scope, {
        'calls': [
          {'name': name, 'arguments': args},
        ],
      }, maxDelegates: 1);
      expect(admitted.single.arguments, args, reason: name);
    }
  });

  test(
    'shipped native schemas admit representative valid calls without generic schema fallback',
    () {
      const arguments = <String, Map<String, Object?>>{
        'web_search': {'query': 'public documentation'},
        'web_extract': {
          'urls': ['https://example.test/documentation'],
        },
        'read_file': {'path': '/chat/a', 'offset': 1, 'limit': 2},
        'write_file': {'path': '/chat/a', 'content': 'controlled'},
        'search_files': {'path': '/chat', 'pattern': '*.txt'},
        'patch': {'path': '/chat/a', 'old_string': 'a', 'new_string': 'b'},
        'execute_code': {'code': 'return 1;'},
        'browser_navigate': {'url': 'https://example.test'},
        'skill_view': {'name': 'controlled'},
        'memory': {
          'target': 'memory',
          'action': 'add',
          'content': 'controlled',
        },
        'tasks': {
          'operations': [
            {'action': 'list'},
          ],
        },
        'delegate_task': {
          'tasks': [
            {'goal': 'Read the controlled source'},
          ],
        },
      };
      for (final entry in arguments.entries) {
        final spec = fixture(
          entry.key,
          schema: const HermesToolSchemaCatalog().functionSchema(entry.key),
        );
        final scope = ToolSurface(
          tools: [spec],
          serverTools: const [],
          aliases: const {},
        );
        expect(
          () => admitNativeToolBatch(scope, {
            'calls': [
              {'name': entry.key, 'arguments': entry.value},
            ],
          }, maxDelegates: 3),
          returnsNormally,
          reason: entry.key,
        );
        final admitted = admitNativeToolBatch(scope, {
          'calls': [
            {'name': entry.key, 'arguments': entry.value},
          ],
        }, maxDelegates: 3);
        expect(admitted.single.name, entry.key, reason: entry.key);
      }
    },
  );
}
