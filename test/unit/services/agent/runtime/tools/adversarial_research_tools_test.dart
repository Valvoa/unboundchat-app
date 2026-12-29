// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/runtime/tools/tool_schema_catalog_adapter.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_capabilities.dart';
import '../../../../../helpers/fake_workspace_file_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_tool_family.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/web/web_extract_executor.dart';
import 'package:unboundchat/services/agent/runtime/web/web_extractor.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';
import 'package:unboundchat/services/api/model_server_tools.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  _Turn(this.canFetch);
  final bool canFetch;
  @override
  final token = AgentRunCancellationToken(runId: 12, syncId: 'test');
  @override
  bool get attended => true;
  @override
  WorkspaceScopeBinding get workspace =>
      const WorkspaceScopeBinding(conversationId: 1);
  @override
  ToolSurface get surface => ToolSurface(
    tools: const [],
    serverTools: canFetch ? const [ModelWebFetch()] : const [],
    aliases: const {},
  );
}

class _Contexts implements RuntimeRunContextRegistry {
  _Contexts({this.canFetch = false});
  final bool canFetch;
  late final _turn = _Turn(canFetch);
  @override
  void bind(int runId, RuntimeTurnScope scope) {}
  @override
  RuntimeTurnScope? lookup(int runId) => _turn;
  @override
  void unbind(int runId) {}
}

class _Store extends Fake
    implements WorkspaceFileStore, WorkspaceOwnedCacheStore {
  int _cacheCount = 0;
  @override
  Future<WorkspaceEntry> publishOwnedText(
    WorkspaceScopeBinding scope,
    String content, {
    required void Function() checkCurrent,
    required int originRunId,
  }) async {
    checkCurrent();
    final entry = await writeText(
      scope,
      WorkspacePath.parse('/chat/.tool_results/page-${++_cacheCount}.md'),
      content,
      actor: WorkspaceActor.agent,
      expectation: const WorkspaceFileExpectation.absent(),
      originRunId: originRunId,
    );
    checkCurrent();
    return entry;
  }

  final writes = <String, String>{};
  @override
  Future<WorkspaceEntry> writeText(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedRevision,
    int? originRunId,
    String? mimeType,
  }) async {
    writes[path.display] = content;
    return WorkspaceEntry(
      fileUuid: 'file',
      path: path,
      kind: WorkspaceEntryKind.file,
      sizeBytes: content.length,
      revision: 1,
      updatedAt: DateTime.utc(2026),
    );
  }
}

class _Transport extends PublicUrlFetchTransport {
  bool offline = false;
  String mime = 'text/plain';
  String content = 'Verified transport fixture evidence.';
  int status = 200;
  String? location;
  int calls = 0;
  int closes = 0;
  bool timeout = false;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    calls++;
    if (offline) throw const SocketException('Injected offline transport');
    if (timeout) throw TimeoutException('Injected deadline');
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: status,
      body: Stream.value(utf8.encode(content)),
      headerReader: (name) => name == HttpHeaders.contentTypeHeader
          ? mime
          : name == HttpHeaders.locationHeader
          ? location
          : null,
      close: () {
        closes++;
      },
    );
  }
}

AgentRun _run() {
  final now = DateTime.utc(2026, 9, 27);
  return AgentRun(
    id: 12,
    title: 'Test',
    query: 'Test',
    runType: 'agent_v2',
    status: AgentRunStatus.running,
    createdAt: now,
    updatedAt: now,
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  );
}

class _Runs extends Fake implements AgentRunRepository {}

class _State extends Fake implements ToolAdapterState {}

class _Kernel extends Fake implements KernelInvoker {
  _Kernel(this.executor);
  final RuntimeWebExtractExecutor executor;
  @override
  Future<KernelInvocationResult> call(
    String name,
    Map<String, Object?> arguments,
  ) async => KernelInvocationResult(
    kernelName: name,
    result: await executor.execute(
      AgentCapabilityCall(
        run: _run(),
        name: name,
        arguments: arguments,
        executionScope: null,
      ),
    ),
    purity: AgentCapabilityPurity.pureRead,
    dispatched: true,
  );
}

// These campaigns execute production extraction against controlled transport and
// storage boundaries. They do not simulate a model turn or live search provider.
void main() {
  final cases = <String, void Function(_Transport)>{
    'offline': (t) => t.offline = true,
    'deadline': (t) => t.timeout = true,
    'empty': (t) => t.content = '',
    'javascript shell': (t) {
      t.mime = 'text/html';
      t.content = '<script>${'x' * 2000}</script><div id="root"></div>';
    },
    'PDF advertised': (t) {
      t.mime = 'application/pdf';
      t.content = '%PDF';
    },
    'PDF disguised': (t) => t.content = '%PDF-1.7 fixture',
    'binary': (t) => t.content = 'data\u0000payload',
    'text above former cap': (t) => t.content = 'x' * (512 * 1024 + 1),
    'oversized': (t) => t.content = 'x' * (4 * 1024 * 1024 + 1),
    'HTTP forbidden': (t) => t.status = 403,
    'HTTP missing': (t) => t.status = 404,
    'redirect loop': (t) {
      t.status = 302;
      t.location = '/loop';
    },
    'cross host redirect': (t) {
      t.status = 302;
      t.location = 'https://other.example.com/file';
    },
    'unsupported MIME': (t) => t.mime = 'application/octet-stream',
    'long evidence spill': (t) =>
        t.content = 'Evidence: climate measurement\n' * 300,
  };
  for (final entry in cases.entries) {
    test(
      'research campaign: ${entry.key}, bounded result then evidence recovery',
      () async {
        final transport = _Transport();
        final store = _Store();
        final executor = RuntimeWebExtractExecutor(
          contexts: _Contexts(),
          files: () => store,
          extractorFactory: (writer) =>
              WebExtractor(transport: transport, spillWriter: writer),
        );
        Future<AgentCapabilityResult> extract(String page) async {
          final outcome = await const WebExtractToolAdapter().execute(
            ToolInvocationContext(
              toolCallId: 'research-$page',
              toolName: 'web_extract',
              arguments: {
                'urls': ['https://example.com/$page'],
                'char_limit': 2000,
              },
              rawArguments: '{}',
              turn: _Turn(false),
              kernel: _Kernel(executor),
              state: _State(),
            ),
          );
          final decoded = jsonDecode(outcome.content) as Map;
          return AgentCapabilityResult.ok(
            Map<String, dynamic>.from(
              (decoded['results'] as List).single as Map,
            ),
          );
        }

        entry.value(transport);
        final damaged = await extract('source');
        expect(transport.calls, lessThanOrEqualTo(4));
        if (entry.key == 'oversized') {
          expect(damaged.data['status'], 'ok');
          expect(damaged.data['error'], isNull);
          expect(damaged.data['truncated'], true);
          expect(store.writes.values.single, 'x' * (4 * 1024 * 1024));
          expect(damaged.data['content'], contains('Partial text saved to:'));
          expect(damaged.data['content'], contains(store.writes.keys.single));
          expect(damaged.data['content'], isNot(contains('Full text saved')));
          expect((damaged.data['content'] as String).length, lessThan(3000));
          expect(transport.closes, 1);
        } else if (entry.key == 'long evidence spill' ||
            entry.key == 'text above former cap') {
          expect(damaged.data['status'], 'ok');
          expect(damaged.data['error'], isNull);
          expect(damaged.data['truncated'], true);
          expect(damaged.data['content'], contains('Full text saved to:'));
          expect(store.writes.values.single, transport.content.trim());
          expect(damaged.data['content'], contains(store.writes.keys.single));
        } else {
          expect(damaged.data['status'], isNot('ok'));
          expect(damaged.data['content'] ?? '', isEmpty);
          expect(damaged.data['error'], isNotEmpty);
          expect(store.writes, isEmpty);
        }
        transport.offline = false;
        transport.timeout = false;
        transport.mime = 'text/plain';
        transport.status = 200;
        transport.location = null;
        transport.content =
            'Recovered source evidence: sample size 27; uncertainty unresolved.';
        final recovered = await extract('recovered');
        expect(recovered.data['status'], 'ok');
        expect(recovered.data['content'], transport.content);
        // Persist a report through the same workspace boundary used by production
        // spill handling, and inspect the resulting artifact rather than assume it.
        final reports = FakeWorkspaceFileStore();
        final reportText = jsonEncode({
          'campaign': entry.key,
          'failed_source': damaged.data,
          'recovered_source': recovered.data,
          'execution':
              'production web adapter/extractor and file capabilities; fixture transport/storage; no model synthesis',
        });
        Future<AgentCapabilityResult> fileCall(
          String name,
          Map<String, Object?> arguments,
        ) =>
            WorkspaceFileCapability(
              name: name,
              store: reports,
              contexts: _Contexts(),
              runs: _Runs(),
            ).execute(
              AgentCapabilityCall(
                run: _run(),
                name: name,
                arguments: arguments,
                executionScope: null,
              ),
            );
        final written = await fileCall('v2_write_file', {
          'path': '/chat/research-report.json',
          'content': reportText,
        });
        expect(written.hasError, false);
        final reopened = await fileCall('v2_read_file', {
          'path': '/chat/research-report.json',
        });
        expect(reopened.hasError, false);
        final numbered = reopened.data['content'] as String;
        final report =
            jsonDecode(numbered.substring(numbered.indexOf('|') + 1)) as Map;
        expect(
          (report['recovered_source'] as Map)['content'],
          transport.content,
        );
        expect(transport.calls, lessThanOrEqualTo(5));
      },
    );
  }
  test('excessive URL batch is rejected before transport', () async {
    final transport = _Transport();
    await expectLater(
      WebExtractor(
        transport: transport,
      ).extract(List.filled(6, 'https://example.com')),
      throwsArgumentError,
    );
    expect(transport.calls, 0);
  });
  test(
    'public adapter rejects excessive batches and normalizes optional types',
    () async {
      final transport = _Transport();
      final executor = RuntimeWebExtractExecutor(
        contexts: _Contexts(),
        files: _Store.new,
        extractorFactory: (writer) =>
            WebExtractor(transport: transport, spillWriter: writer),
      );
      Future<ToolExecutionOutcome> invoke(Map<String, Object?> arguments) =>
          const WebExtractToolAdapter().execute(
            ToolInvocationContext(
              toolCallId: 'bad-input',
              toolName: 'web_extract',
              arguments: arguments,
              rawArguments: '{}',
              turn: _Turn(false),
              kernel: _Kernel(executor),
              state: _State(),
            ),
          );
      final excess = await invoke({
        'urls': List.filled(6, 'https://example.com'),
      });
      expect(excess.content, contains('one to five'));
      expect(transport.calls, 0);
      for (final invalidLimit in ['2000', 2.5, false, <String>[]]) {
        final result = await invoke({
          'urls': ['https://example.com'],
          'char_limit': invalidLimit,
        });
        final page =
            ((jsonDecode(result.content) as Map)['results'] as List).single
                as Map;
        expect(page['content'], transport.content);
        expect(page['status'], 'ok');
      }
      expect(transport.calls, 4);
    },
  );
  test(
    'advertised PDF workflow agrees with production extraction capability',
    () async {
      final schema = const HermesToolSchemaCatalog().functionSchema(
        'web_extract',
      );
      final description = (schema['function'] as Map)['description'] as String;
      expect(description, contains('verified local source-cache path'));
      expect(description, contains('pdf_read'));
      expect(description, contains('do not claim unread pages were inspected'));
      expect(description, isNot(contains('Also works with PDF URLs')));
      final transport = _Transport()
        ..mime = 'application/pdf'
        ..content = '%PDF-1.7';
      final executor = RuntimeWebExtractExecutor(
        contexts: _Contexts(),
        files: _Store.new,
        extractorFactory: (writer) =>
            WebExtractor(transport: transport, spillWriter: writer),
      );
      final outcome = await const WebExtractToolAdapter().execute(
        ToolInvocationContext(
          toolCallId: 'schema-pdf',
          toolName: 'web_extract',
          arguments: const {
            'urls': ['https://example.com/paper.pdf'],
          },
          rawArguments: '{}',
          turn: _Turn(false),
          kernel: _Kernel(executor),
          state: _State(),
        ),
      );
      final page =
          ((jsonDecode(outcome.content) as Map)['results'] as List).single
              as Map;
      expect(page['status'], 'error');
      expect(page['content'], isNull);
      expect(page['fallback'], isNull);
      expect(page['error_type'], 'pdf_read_unavailable');
    },
  );
  test(
    'PDF uses no paid provider fallback regardless of provider availability',
    () async {
      for (final canFetch in [false, true]) {
        final transport = _Transport()
          ..mime = 'application/pdf'
          ..content = '%PDF-1.7';
        final executor = RuntimeWebExtractExecutor(
          contexts: _Contexts(canFetch: canFetch),
          files: _Store.new,
          extractorFactory: (writer) =>
              WebExtractor(transport: transport, spillWriter: writer),
        );
        final result = await executor.execute(
          AgentCapabilityCall(
            run: _run(),
            name: 'v2_web_extract_url',
            arguments: const {'url': 'https://example.com/paper.pdf'},
            executionScope: null,
          ),
        );
        expect(result.data['fallback'], isNull);
        expect(result.data['error_type'], 'pdf_read_unavailable');
        expect(result.data['content'], isNull);
      }
    },
  );
}
