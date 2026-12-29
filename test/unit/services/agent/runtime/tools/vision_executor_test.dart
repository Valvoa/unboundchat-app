// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:async';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/trace/agent_fault_classifier.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/runtime/session_message.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/media/media_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/media/vision_executor.dart';
import 'package:unboundchat/services/tools/public_url_fetch_transport.dart';

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  @override
  final AgentRunCancellationToken token = AgentRunCancellationToken(
    runId: 12,
    syncId: 'controlled-vision-turn',
  );
  @override
  WorkspaceScopeBinding get workspace =>
      const WorkspaceScopeBinding(conversationId: 1, projectId: 2);
}

class _Kernel extends Fake implements KernelInvoker {}

class _State extends Fake implements ToolAdapterState {}

class _Contexts implements RuntimeRunContextRegistry {
  final _Turn turn = _Turn();
  @override
  void bind(int runId, RuntimeTurnScope scope) {}
  @override
  RuntimeTurnScope? lookup(int runId) => turn;
  @override
  void unbind(int runId) {}
}

class _Store extends Fake implements WorkspaceFileStore {
  _Store({this.missing = false, this.size = 3, this.mime = 'image/png'});
  final bool missing;
  final int size;
  final String mime;
  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async => missing
      ? null
      : WorkspaceEntry(
          fileUuid: 'image',
          path: path,
          kind: WorkspaceEntryKind.file,
          mimeType: mime,
          sizeBytes: size,
          revision: 1,
          updatedAt: DateTime.utc(2026),
        );

  @override
  Future<Uint8List> readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 26214400,
  }) async => Uint8List.fromList([1, 2, 3]);
}

const _pngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4'
    'nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg==';

class _Transport extends PublicUrlFetchTransport {
  int calls = 0;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    calls++;
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: HttpStatus.ok,
      body: Stream.value(base64Decode(_pngBase64)),
      headerReader: (name) =>
          name == HttpHeaders.contentTypeHeader ? 'image/png' : null,
      close: () {},
    );
  }
}

class _HeldTransport extends PublicUrlFetchTransport {
  _HeldTransport() {
    body = StreamController<List<int>>(
      onListen: () => entered.complete(),
      onCancel: () {
        bodyCancelled = true;
      },
    );
  }
  late final StreamController<List<int>> body;
  final entered = Completer<void>();
  bool bodyCancelled = false;
  bool signalObserved = false;
  int closes = 0;
  int requests = 0;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    requests++;
    unawaited(
      cancellationSignal?.then<void>((_) {
        signalObserved = true;
      }),
    );
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: HttpStatus.ok,
      body: body.stream,
      headerReader: (name) =>
          name == HttpHeaders.contentTypeHeader ? 'image/png' : null,
      close: () {
        closes++;
      },
    );
  }
}

class _RedirectTransport extends PublicUrlFetchTransport {
  int requests = 0;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    requests++;
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: HttpStatus.found,
      body: const Stream.empty(),
      headerReader: (name) => name == HttpHeaders.locationHeader
          ? 'https://other.example.test/a.png'
          : null,
      close: () {},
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

void main() {
  for (final fixture in [
    (_Store(missing: true), 'not_found'),
    (_Store(size: 10 * 1024 * 1024 + 1), 'too_large'),
    (_Store(mime: 'image/avif'), 'unsupported_format'),
  ]) {
    test(
      'workspace vision reports ${fixture.$2} without model configuration',
      () async {
        final result =
            await RuntimeVisionFileExecutor(
              contexts: _Contexts(),
              files: () => fixture.$1,
            ).execute(
              AgentCapabilityCall(
                run: _run(),
                name: 'v2_vision_analyze_file',
                arguments: const {'path': '/chat/PRIVATE.png'},
                executionScope: null,
              ),
            );
        expect(result.faultCode, fixture.$2);
        expect(result.errorOrigin, 'vision.admission');
        expect(result.errorOrigin, isNot(contains('PRIVATE')));
      },
    );
  }

  test('local image refusal retains a content-free admission cause', () async {
    final result =
        await RuntimeVisionFileExecutor(
          contexts: _Contexts(),
          files: _Store.new,
        ).execute(
          AgentCapabilityCall(
            run: _run(),
            name: 'v2_vision_analyze_file',
            arguments: const {'path': '/home/PRIVATE.png'},
            executionScope: null,
          ),
        );
    expect(result.faultCode, 'arguments_invalid');
    expect(result.errorOrigin, 'vision.admission');
    expect(result.errorOrigin, isNot(contains('PRIVATE')));
  });

  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'vision validation reports stable argument, size and format causes',
    () async {
      final executor = RuntimeVisionDataExecutor(_Contexts());
      for (final (value, code) in [
        ('not an image', 'arguments_invalid'),
        ('data:image/png;base64,***', 'arguments_invalid'),
        ('data:image/svg+xml;base64,AQID', 'unsupported_format'),
      ]) {
        final result = await executor.execute(
          AgentCapabilityCall(
            run: _run(),
            name: 'v2_vision_analyze_data',
            arguments: {'data_url': value},
            executionScope: null,
          ),
        );
        expect(
          AgentFaultClassifier.capability(result, 'vision_analyze')?.code,
          code,
        );
      }
    },
  );
  for (final (failure, code) in <(Object, String)>[
    (StateError('PRIVATE_CAUSE'), 'image_fetch_failed'),
    (UnsupportedError('PRIVATE_CAUSE'), 'image_fetch_failed'),
    (Exception('PRIVATE_CAUSE'), 'image_fetch_failed'),
    (const SocketException('Failed host lookup'), 'dns_failed'),
    (const SocketException('No route'), 'network_unreachable'),
    (const HandshakeException('bad certificate'), 'tls_failed'),
    (TimeoutException('header wait'), 'timeout'),
    (const PublicUrlFetchTransportException('no_public_address'), 'dns_failed'),
  ]) {
    test('vision retains the transport cause: $code', () async {
      final executor = RuntimeVisionUrlExecutor(
        _Contexts(),
        transport: _FailureTransport(failure),
      );
      final result = await executor.execute(
        AgentCapabilityCall(
          run: _run(),
          name: 'v2_vision_analyze_url',
          arguments: {'url': 'https://example.com/image.png'},
          executionScope: null,
        ),
      );
      expect(
        AgentFaultClassifier.capability(result, 'vision_analyze')?.code,
        code,
      );
      final publicCode = failure is TimeoutException
          ? 'timed_out'
          : 'image_fetch_failed';
      expect(result.data['error_type'], publicCode);
      expect(result.error, publicCode);
    });
  }
  for (final status in [400, 401, 403, 404, 429, 503]) {
    test('vision retains HTTP $status without response content', () async {
      final executor = RuntimeVisionUrlExecutor(
        _Contexts(),
        transport: _StatusTransport(status),
      );
      final result = await executor.execute(
        AgentCapabilityCall(
          run: _run(),
          name: 'v2_vision_analyze_url',
          arguments: {'url': 'https://example.com/image.png'},
          executionScope: null,
        ),
      );
      expect(
        AgentFaultClassifier.capability(result, 'vision_analyze')?.code,
        AgentFaultClassifier.httpCode(status),
      );
      expect(result.data['error_type'], 'image_http_status');
      expect(result.error, 'image_http_status');
      expect(result.faultCode, AgentFaultClassifier.httpCode(status));
    });
  }

  test('vision adapter chooses file, project and URL permission gates', () {
    const adapter = VisionToolAdapter(_Store.new);
    List<PlannedKernelInvocation>? plan(String source) => adapter.preview(
      ToolInvocationContext(
        toolCallId: 'call',
        toolName: 'vision_analyze',
        arguments: {'image_url': source, 'question': 'What is here?'},
        rawArguments: '{}',
        turn: _Turn(),
        kernel: _Kernel(),
        state: _State(),
      ),
    );
    expect(plan('/chat/a.png')!.single.kernelName, 'v2_vision_analyze_file');
    expect(
      plan('/project/a.png')!.single.kernelName,
      'v2_project_vision_analyze_file',
    );
    expect(
      plan('https://example.com/a.png')!.single.kernelName,
      'v2_vision_analyze_url',
    );
    expect(
      plan('data:image/png;base64,AQID')!.single.kernelName,
      'v2_vision_analyze_data',
    );
  });

  test(
    'vision accepts path alias and gives exact source names on error',
    () async {
      const adapter = VisionToolAdapter(_Store.new);
      ToolInvocationContext context(Map<String, Object?> args) =>
          ToolInvocationContext(
            toolCallId: 'alias',
            toolName: 'vision_analyze',
            arguments: args,
            rawArguments: '{}',
            turn: _Turn(),
            kernel: _Kernel(),
            state: _State(),
          );
      expect(
        adapter
            .preview(context({'path': '/chat/a.png', 'question': 'look'}))!
            .single
            .arguments['path'],
        '/chat/a.png',
      );
      final error = await adapter.execute(context({'file': '/chat/a.png'}));
      expect(error.content, contains('Use path for workspace files'));
      expect(error.content, contains('image_url'));
      expect(
        AgentFaultClassifier.result(
          Map<String, Object?>.from(jsonDecode(error.content) as Map),
        )?.code,
        'arguments_invalid',
      );
    },
  );

  test('vision needs exactly one source without a wire-schema oneOf', () async {
    const adapter = VisionToolAdapter(_Store.new);
    ToolInvocationContext context(Map<String, Object?> args) =>
        ToolInvocationContext(
          toolCallId: 'sources',
          toolName: 'vision_analyze',
          arguments: {...args, 'question': 'look'},
          rawArguments: '{}',
          turn: _Turn(),
          kernel: _Kernel(),
          state: _State(),
        );
    // Anthropic rejects a top-level oneOf, so the adapter alone refuses
    // neither and both. The fake kernel throws if either reaches it.
    for (final args in <Map<String, Object?>>[
      {},
      {'path': '/chat/a.png', 'image_url': 'https://example.com/a.png'},
    ]) {
      expect(adapter.preview(context(args)), isNull);
      final error = await adapter.execute(context(args));
      expect(error.outcome, SessionToolOutcome.error);
      expect(error.content, contains('Provide only one source'));
      expect(error.content, isNot(contains('a.png')));
      expect(
        AgentFaultClassifier.result(
          Map<String, Object?>.from(jsonDecode(error.content) as Map),
        )?.code,
        'arguments_invalid',
      );
    }
    expect(
      adapter.preview(context({'path': '/chat/a.png'}))!.single.kernelName,
      'v2_vision_analyze_file',
    );
    expect(
      adapter
          .preview(context({'image_url': 'https://example.com/a.png'}))!
          .single
          .kernelName,
      'v2_vision_analyze_url',
    );
  });
  test(
    'vision rejects unsupported attachment with its precise fault',
    () async {
      const adapter = VisionToolAdapter(_Store.new);
      final context = ToolInvocationContext(
        toolCallId: 'format',
        toolName: 'vision_analyze',
        arguments: {},
        rawArguments: '{}',
        turn: _Turn(),
        kernel: _Kernel(),
        state: _State(),
      );
      final unsupported = await adapter.completeAfterRestart(
        context,
        pausedInvocationIndex: 0,
        earlierInvocationResults: [],
        pausedResult: KernelInvocationResult(
          kernelName: 'v2_vision_analyze_file',
          result: AgentCapabilityResult.ok(
            {},
            imageAttachments: [
              const AgentCapabilityImageAttachment(
                base64Data: 'AQID',
                mimeType: 'image/avif',
                fileName: 'unused',
              ),
            ],
          ),
          purity: AgentCapabilityPurity.pureRead,
          dispatched: true,
        ),
      );
      expect(
        AgentFaultClassifier.result(
          Map<String, Object?>.from(jsonDecode(unsupported.content) as Map),
        )?.code,
        'unsupported_format',
      );
    },
  );
  test('workspace vision attaches the file bytes', () async {
    final executor = RuntimeVisionFileExecutor(
      contexts: _Contexts(),
      files: _Store.new,
    );
    final result = await executor.execute(
      AgentCapabilityCall(
        run: _run(),
        name: 'v2_vision_analyze_file',
        arguments: const {'path': '/chat/a.png', 'question': 'What is here?'},
        executionScope: null,
      ),
    );
    expect(result.imageAttachments.single.mimeType, 'image/png');
    expect(result.imageAttachments.single.base64Data, 'AQID');
  });

  test('public URL vision attaches the downloaded image bytes', () async {
    final executor = RuntimeVisionUrlExecutor(
      _Contexts(),
      transport: _Transport(),
    );
    final result = await executor.execute(
      AgentCapabilityCall(
        run: _run(),
        name: 'v2_vision_analyze_url',
        arguments: const {
          'url': 'https://example.com/a.png',
          'question': 'Look',
        },
        executionScope: null,
      ),
    );
    expect(result.imageAttachments.single.base64Data, _pngBase64);
  });

  test(
    'public URL vision Stop cancels held bytes and joins exact response cleanup without publication',
    () async {
      final transport = _HeldTransport();
      addTearDown(transport.body.close);
      final cancelled = Completer<void>();
      var stopped = false;
      final execution =
          RuntimeVisionUrlExecutor(_Contexts(), transport: transport).execute(
            AgentCapabilityCall(
              run: _run(),
              name: 'v2_vision_analyze_url',
              arguments: const {'url': 'https://example.com/a.png'},
              executionScope: null,
              cancellationSignal: cancelled.future,
              isCancelled: () => stopped,
            ),
          );
      final rejected = expectLater(
        execution,
        throwsA(isA<AgentCapabilityCancelledException>()),
      );
      await transport.entered.future;
      stopped = true;
      cancelled.complete();
      await rejected;
      expect(transport.bodyCancelled, isTrue);
      expect(transport.signalObserved, isTrue);
      expect(transport.closes, 1);
      expect(transport.requests, 1);
    },
  );

  test(
    'public URL vision refuses a redirect without a second dispatch',
    () async {
      final transport = _RedirectTransport();
      final result =
          await RuntimeVisionUrlExecutor(
            _Contexts(),
            transport: transport,
          ).execute(
            AgentCapabilityCall(
              run: _run(),
              name: 'v2_vision_analyze_url',
              arguments: const {'url': 'https://example.com/a.png'},
              executionScope: null,
            ),
          );
      expect(result.hasError, isTrue);
      expect(result.imageAttachments, isEmpty);
      expect(transport.requests, 1);
    },
  );
  test('cancelled real turn token prevents public vision fetch', () async {
    final contexts = _Contexts();
    final transport = _Transport();
    contexts.turn.token.cancel();
    final result =
        await RuntimeVisionUrlExecutor(contexts, transport: transport).execute(
          AgentCapabilityCall(
            run: _run(),
            name: 'v2_vision_analyze_url',
            arguments: const {
              'url': 'https://example.com/a.png',
              'question': 'Look',
            },
            executionScope: null,
          ),
        );
    expect(result.error, 'cancelled');
    expect(result.imageAttachments, isEmpty);
    expect(transport.calls, 0);
  });

  test('inline vision attaches a bounded data URL', () async {
    final result = await RuntimeVisionDataExecutor(_Contexts()).execute(
      AgentCapabilityCall(
        run: _run(),
        name: 'v2_vision_analyze_data',
        arguments: const {'data_url': 'data:image/png;base64,AQID'},
        executionScope: null,
      ),
    );
    expect(result.imageAttachments.single.base64Data, 'AQID');
  });
}

class _FailureTransport extends PublicUrlFetchTransport {
  _FailureTransport(this.failure);
  final Object failure;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async => throw failure;
}

class _StatusTransport extends PublicUrlFetchTransport {
  _StatusTransport(this.status);
  final int status;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async => PublicUrlFetchResponse(
    uri: uri,
    statusCode: status,
    body: const Stream.empty(),
    headerReader: (_) => null,
    close: () {},
  );
}
