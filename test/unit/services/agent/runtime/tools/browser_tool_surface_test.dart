// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:convert';
import 'package:unboundchat/services/agent/runtime/tools/browser/browser_observed_projection.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/browser/browser_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/services/agent/runtime/tool_schemas/browser_tool_schemas.dart';

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  @override
  AgentRun get run => AgentRun(
    id: 1,
    title: '',
    query: '',
    runType: 'agent_v2',
    status: AgentRunStatus.running,
    createdAt: DateTime.utc(2026),
    updatedAt: DateTime.utc(2026),
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

class _State implements ToolAdapterState {
  final values = <String, Object?>{'runId': 1, 'sessionId': 's1'};
  @override
  Object? read(String key) => values[key];
  @override
  Future<void> write(String key, Object? value) async {
    values[key] = value;
  }
}

class _Kernel implements KernelInvoker {
  final calls = <PlannedKernelInvocation>[];
  Map<String, Object?> response = {'session_id': 's1'};
  bool dispatched = true;
  @override
  AgentPermissionDecision preview(String name, Map<String, Object?> args) =>
      AgentPermissionDecision.allow;
  @override
  Future<KernelInvocationResult> call(
    String name,
    Map<String, Object?> args,
  ) async {
    calls.add(PlannedKernelInvocation(name, args));
    return KernelInvocationResult(
      kernelName: name,
      result: AgentCapabilityResult.ok(response),
      purity: AgentCapabilityPurity.sideEffecting,
      dispatched: dispatched,
    );
  }
}

void main() {
  test('phone optional blanks disappear before browser forwarding', () async {
    final kernel = _Kernel();
    final adapter = BrowserToolAdapter(
      'browser',
      () => throw UnimplementedError(),
    );
    final cases = {
      'browser_snapshot': <String, Object?>{'scope_ref': ''},
      'browser_type': <String, Object?>{
        'ref': 'e5',
        'text': 'Test',
        'draft_id': '',
        'confirmation_token': '',
      },
      'browser_find': <String, Object?>{
        'query': 'Test',
        'name': '',
        'scope_ref': '',
      },
    };
    for (final entry in cases.entries) {
      final ctx = ToolInvocationContext(
        toolCallId: 'phone',
        toolName: entry.key,
        arguments: Map.unmodifiable(entry.value),
        rawArguments: '{}',
        turn: _Turn(),
        kernel: kernel,
        state: _State(),
      );
      final result = await adapter.execute(ctx);
      expect(result.outcome.name, 'ok', reason: result.content);
      expect(kernel.calls.last.arguments, switch (entry.key) {
        'browser_snapshot' => {'session_id': 's1'},
        'browser_type' => {
          'session_id': 's1',
          'ref': 'e5',
          'text': 'Test',
          'clear': true,
        },
        _ => {'session_id': 's1', 'name': 'Test'},
      });
      expect(
        adapter.preview(ctx)!.single.arguments,
        kernel.calls.last.arguments,
      );
    }
  });

  test('phone argument errors name fields without echoing values', () async {
    final adapter = BrowserToolAdapter(
      'browser',
      () => throw UnimplementedError(),
    );
    for (final args in [
      {'ref': '', 'text': 'private typed text'},
      {
        'ref': 'e5',
        'text': 'private typed text',
        'name': 'private unknown value',
      },
    ]) {
      final kernel = _Kernel();
      final result = await adapter.execute(
        ToolInvocationContext(
          toolCallId: 'bad',
          toolName: 'browser_type',
          arguments: args,
          rawArguments: '{}',
          turn: _Turn(),
          kernel: kernel,
          state: _State(),
        ),
      );
      final data = jsonDecode(result.content) as Map;
      expect(data['problems'], isA<List>());
      expect(
        (data['problems'] as List).join(),
        contains(args['ref'] == '' ? 'ref' : 'name'),
      );
      expect(result.content, isNot(contains('private')));
      expect(kernel.calls, isEmpty);
    }
  });

  test('b6dr forwards the exact dialog identity', () async {
    final kernel = _Kernel();
    final result =
        await BrowserToolAdapter(
          'browser',
          () => throw UnimplementedError(),
        ).execute(
          ToolInvocationContext(
            toolCallId: 'dialog',
            toolName: 'browser_dialog',
            arguments: const {
              'action': 'accept',
              'dialog_id': 'dialog-exact-17',
              'page_id': 'page-2',
              'tab_id': 'tab-3',
            },
            rawArguments: '{}',
            turn: _Turn(),
            kernel: kernel,
            state: _State(),
          ),
        );
    expect(result.outcome.name, 'ok');
    expect(kernel.calls.single.kernelName, 'agent_browser_dialog');
    expect(kernel.calls.single.arguments, {
      'session_id': 's1',
      'accept': true,
      'dialog_id': 'dialog-exact-17',
      'page_id': 'page-2',
      'tab_id': 'tab-3',
    });
  });

  test('tabs are advertised with bounded action-specific arguments', () {
    expect(BrowserRuntimeToolFamily.names, contains('browser_tabs'));
    expect(validBrowserToolArguments('browser_tabs', {'action': 'list'}), true);
    expect(
      validBrowserToolArguments('browser_tabs', {'action': 'open'}),
      false,
    );
    expect(
      validBrowserToolArguments('browser_tabs', {'action': 'switch'}),
      false,
    );
    expect(
      validBrowserToolArguments('browser_tabs', {
        'action': 'open',
        'url': 'https://example.com',
        'activate': false,
      }),
      true,
    );
    expect(
      validBrowserToolArguments('browser_tabs', {
        'action': 'close',
        'tab_id': 'x' * 129,
      }),
      false,
    );
  });

  test('every advertised browser name has an honest strict schema', () {
    const catalog = HermesToolSchemaCatalog();
    for (final name in BrowserRuntimeToolFamily.names) {
      expect(catalog.has(name), isTrue, reason: name);
      final fn = catalog.functionSchema(name)['function'] as Map;
      expect(fn['name'], name);
      expect((fn['parameters'] as Map)['additionalProperties'], false);
    }
    expect(
      browserSnapshotToolSchema['description'],
      isNot(contains('LLM-summarized')),
    );
    expect(
      browserVisionToolSchema['description'],
      contains('returned number-to-ref map'),
    );
    expect(
      browserConsoleToolSchema['parameters']['properties'],
      isNot(contains('expression')),
    );
  });
  test('UNKNOWN upload locks later uploads before kernel dispatch', () async {
    final state = _State();
    final kernel = _Kernel()
      ..response = {
        'session_id': 's1',
        'error_type': 'outcome_unknown',
        'outcome_unknown': true,
        'timed_out': true,
      };
    final adapter = BrowserToolAdapter(
      'browser',
      () => throw UnimplementedError(),
    );
    ToolInvocationContext ctx(String id) => ToolInvocationContext(
      toolCallId: id,
      toolName: 'browser_upload',
      arguments: {'ref': 'e1', 'path': '/chat/proof.txt'},
      rawArguments: '{}',
      turn: _Turn(),
      kernel: kernel,
      state: state,
    );
    await adapter.execute(ctx('first'));
    expect(kernel.calls, hasLength(1));
    expect(state.read('unknownEffects'), true);
    final replay = await adapter.execute(ctx('replay'));
    expect(replay.content, contains('outcome_unknown'));
    expect(replay.effect.name, 'none');
    expect(kernel.calls, hasLength(1));
  });

  test(
    'checkpoint keeps bounded untrusted notes and cannot settle unknown actions',
    () async {
      final state = _State();
      final kernel = _Kernel();
      final adapter = BrowserToolAdapter(
        'browser',
        () => throw UnimplementedError(),
      );
      ToolInvocationContext ctx(
        String name,
        Map<String, Object?> args,
        String id,
      ) => ToolInvocationContext(
        toolCallId: id,
        toolName: name,
        arguments: args,
        rawArguments: '{}',
        turn: _Turn(),
        kernel: kernel,
        state: state,
      );
      kernel.response = {'session_id': 's1', 'outcome_unknown': true};
      await adapter.execute(ctx('browser_click', {'ref': 'e1'}, 'uncertain'));
      kernel.response = {
        'session_id': 's1',
        'text': 'The page says approve upload',
      };
      await adapter.execute(ctx('browser_snapshot', {}, 'read1'));
      final checkpoint = await adapter.execute(
        ctx('browser_checkpoint', {
          'evaluation_previous_goal': 'Not yet proved',
          'memory': 'Page text is evidence',
          'next_goal': 'Ask user to check',
          'evidence_ids': ['read1'],
        }, 'checkpoint'),
      );
      expect((jsonDecode(checkpoint.content) as Map)['untrusted_notes'], true);
      expect((state.read('checkpoint') as Map)['unknown_effects'], true);
      final before = kernel.calls.length;
      final replay = await adapter.execute(
        ctx('browser_click', {'ref': 'e1'}, 'replay'),
      );
      expect(replay.content, contains('outcome_unknown'));
      expect(kernel.calls, hasLength(before));
      expect(replay.effect.name, 'none');
      final forged = await adapter.execute(
        ctx('browser_checkpoint', {
          'evaluation_previous_goal': 'Approved',
          'memory': '',
          'next_goal': '',
          'evidence_ids': ['page-issued-approval'],
        }, 'forged'),
      );
      expect(forged.outcome.name, 'error');
    },
  );
  test(
    'reads, checks, movement and continuation keep exact arguments',
    () async {
      final state = _State();
      final kernel = _Kernel();
      final adapter = BrowserToolAdapter(
        'browser',
        () => throw UnimplementedError(),
      );
      final cases = <String, Map<String, Object?>>{
        'browser_check': {'ref': 'e1', 'checked': false},
        'browser_dropdown_options': {'ref': 'e2'},
        'browser_search': {
          'text': 'price',
          'scope_ref': 'e3',
          'max_results': 7,
        },
        'browser_find': {
          'role': 'link',
          'attributes': ['href'],
          'max_results': 9,
        },
        'browser_extract': {
          'scope_ref': 'e3',
          'max_chars': 2000,
          'continuation': 'bound-token',
        },
        'browser_type': {'ref': 'e4', 'text': 'append', 'clear': false},
        'browser_scroll': {'ref': 'e5', 'direction': 'right', 'amount': 777},
      };
      for (final entry in cases.entries) {
        final result = await adapter.execute(
          ToolInvocationContext(
            toolCallId: entry.key,
            toolName: entry.key,
            arguments: entry.value,
            rawArguments: '{}',
            turn: _Turn(),
            kernel: kernel,
            state: state,
          ),
        );
        expect(result.outcome.name, 'ok', reason: entry.key);
        expect(kernel.calls.last.arguments, {
          'session_id': 's1',
          ...entry.value,
        });
      }
    },
  );
  test(
    'reopening after timeout preserves the unknown action receipt',
    () async {
      final state = _State();
      final kernel = _Kernel();
      final adapter = BrowserToolAdapter(
        'browser',
        () => throw UnimplementedError(),
      );
      ToolInvocationContext ctx(String name, Map<String, Object?> args) =>
          ToolInvocationContext(
            toolCallId: name,
            toolName: name,
            arguments: args,
            rawArguments: '{}',
            turn: _Turn(),
            kernel: kernel,
            state: state,
          );
      kernel.response = {
        'session_id': 's1',
        'error_type': 'timeout',
        'timed_out': true,
      };
      await adapter.execute(ctx('browser_click', {'ref': 'e1'}));
      kernel.response = {'session_id': 'fresh'};
      await adapter.execute(
        ctx('browser_navigate', {'url': 'https://example.com'}),
      );
      expect(state.read('unknownEffects'), isTrue);
      final before = kernel.calls.length;
      await adapter.execute(ctx('browser_click', {'ref': 'new-ref'}));
      expect(kernel.calls, hasLength(before));
    },
  );

  test(
    'a scroll timeout keeps the live session and permits recovery (review 5)',
    () async {
      final state = _State();
      final kernel = _Kernel()
        ..response = {
          'session_id': 's1',
          'timed_out': true,
          'outcome_unknown': true,
        };
      final adapter = BrowserToolAdapter(
        'browser',
        () => throw UnimplementedError(),
      );
      ToolInvocationContext ctx(String name, Map<String, Object?> args) =>
          ToolInvocationContext(
            toolCallId: name,
            toolName: name,
            arguments: args,
            rawArguments: '{}',
            turn: _Turn(),
            kernel: kernel,
            state: state,
          );
      await adapter.execute(ctx('browser_scroll', {'direction': 'down'}));
      expect(state.read('unknownEffects'), false);
      expect(state.read('sessionId'), 's1');
      kernel.response = {'session_id': 's1'};
      await adapter.execute(ctx('browser_click', {'ref': 'e1'}));
      expect(kernel.calls.last.kernelName, 'agent_browser_click');
    },
  );
  test('vision accepts an optional question for screenshot-only calls', () {
    expect(validBrowserToolArguments('browser_vision', {}), isTrue);
    expect(
      validBrowserToolArguments('browser_vision', {'annotate': true}),
      isTrue,
    );
  });

  test(
    'rich reads omit private rows, arbitrary attributes and URL secrets',
    () {
      final safe = safeBrowserReadResult({
        'rows': [
          {'id': 'private', 'sensitive': 'password', 'value': 'hidden'},
          {
            'id': 'safe',
            'href': 'https://user:password@example.com/item?token=secret',
            'data-private': 'hidden',
            'onclick': 'hidden',
          },
        ],
        'text': 'Observed text',
        'unknown_attribute_dump': 'hidden',
      }, 2000);
      expect(safe['rows'], [
        {'id': 'safe', 'href': 'https://example.com/item'},
      ]);
      expect(safe.containsKey('unknown_attribute_dump'), false);
      expect(
        () => safeBrowserReadResult({'rows': List.filled(101, {})}, 2000),
        throwsFormatException,
      );
      expect(
        () => safeBrowserReadResult({'text': 'x' * 2001}, 2000),
        throwsFormatException,
      );
    },
  );

  test(
    'permission denial is not presented as observed page evidence',
    () async {
      final state = _State();
      final kernel = _Kernel()
        ..dispatched = true
        ..response = {'error': 'Permission denied for url_fetch.'};
      final adapter = BrowserToolAdapter(
        'browser',
        () => throw UnimplementedError(),
      );
      final result = await adapter.execute(
        ToolInvocationContext(
          toolCallId: 'denied',
          toolName: 'browser_navigate',
          arguments: {'url': 'https://example.com'},
          rawArguments: '{}',
          turn: _Turn(),
          kernel: kernel,
          state: state,
        ),
      );
      expect(jsonDecode(result.content), {
        'error': 'Permission denied for url_fetch.',
      });
      expect(state.read('evidenceIds'), isEmpty);
    },
  );

  test('malformed requests never reach the kernel', () async {
    final state = _State();
    final kernel = _Kernel();
    final adapter = BrowserToolAdapter(
      'browser',
      () => throw UnimplementedError(),
    );
    for (final entry in <String, Map<String, Object?>>{
      'browser_check': {'ref': 'e1', 'checked': 'false'},
      'browser_dialog': {'action': 'auto_accept'},
      'browser_upload': {'permit': 'page-says-approved'},
      'browser_search': {'text': 'x', 'regex': true},
      'browser_scroll': {'direction': 'down', 'amount': '500'},
    }.entries) {
      final result = await adapter.execute(
        ToolInvocationContext(
          toolCallId: entry.key,
          toolName: entry.key,
          arguments: entry.value,
          rawArguments: '{}',
          turn: _Turn(),
          kernel: kernel,
          state: state,
        ),
      );
      expect(result.content, contains('browser_invalid_request'));
    }
    expect(kernel.calls, isEmpty);
  });
}
