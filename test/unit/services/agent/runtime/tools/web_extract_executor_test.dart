// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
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

import '../../../../../helpers/test_database.dart';

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  _Turn(this.canFetch);
  final bool canFetch;
  @override
  final token = AgentRunCancellationToken(runId: 12, syncId: 'test');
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
    implements
        WorkspaceFileStore,
        WorkspaceGuardedFileWriter,
        WorkspaceOwnedCacheStore {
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
  Future<WorkspaceEntry> writeTextGuarded(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required WorkspaceActor actor,
    required void Function() checkCurrent,
    int? originRunId,
    String? mimeType,
  }) {
    checkCurrent();
    return writeText(
      scope,
      path,
      content,
      actor: actor,
      originRunId: originRunId,
      mimeType: mimeType,
    );
  }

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

class _UncertainStore extends _Store {
  @override
  Future<WorkspaceEntry> publishOwnedText(
    WorkspaceScopeBinding scope,
    String content, {
    required void Function() checkCurrent,
    required int originRunId,
  }) async {
    checkCurrent();
    throw const WorkspaceGuardedPublicationUncertain();
  }
}

class _HeldPaths extends WorkspaceStoragePaths {
  _HeldPaths(super.root);
  bool holding = false;
  String? candidate;
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<String> writeUnique(String fileUuid, Uint8List bytes) async {
    final locator = await super.writeUnique(fileUuid, bytes);
    if (holding) {
      candidate = locator;
      entered.complete();
      await release.future;
    }
    return locator;
  }
}

class _UnknownStore extends Fake implements WorkspaceFileStore {}

class _Transport extends PublicUrlFetchTransport {
  _Transport(this.mime, this.content, {this.statusCode = HttpStatus.ok});
  final int statusCode;
  final String mime;
  final String content;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async => PublicUrlFetchResponse(
    uri: uri,
    statusCode: statusCode,
    body: Stream.value(utf8.encode(content)),
    headerReader: (name) => name == HttpHeaders.contentTypeHeader ? mime : null,
    close: () {},
  );
}

class _SocketFailureTransport extends PublicUrlFetchTransport {
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    throw const SocketException('controlled unavailable route');
  }
}

class _MalformedHeaderTransport extends PublicUrlFetchTransport {
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async => PublicUrlFetchResponse(
    uri: uri,
    statusCode: 200,
    body: const Stream.empty(),
    headerReader: (_) => throw const FormatException('private header fixture'),
    close: () {},
  );
}

class _MalformedExtractor extends WebExtractor {
  _MalformedExtractor({
    this.error = const FormatException(
      'sensitive response fixture must not escape',
    ),
  });
  final Object error;
  @override
  Future<List<WebExtractPage>> extract(
    List<String> urls, {
    int charLimit = 15000,
    Future<void>? cancellationSignal,
  }) async => throw error;
}

class _StreamingTransport extends PublicUrlFetchTransport {
  _StreamingTransport(this.body);
  final Stream<List<int>> body;
  bool closed = false;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async => PublicUrlFetchResponse(
    uri: uri,
    statusCode: 200,
    body: body,
    headerReader: (name) =>
        name == HttpHeaders.contentTypeHeader ? 'text/plain' : null,
    close: () {
      closed = true;
    },
  );
}

class _ReadCaseTransport extends PublicUrlFetchTransport {
  _ReadCaseTransport({
    this.status = 200,
    this.mime = 'text/html',
    this.body = 'PRIVATE RESPONSE BODY',
    this.thrown,
    this.redirect = false,
    this.location = '/loop',
    this.badBody = false,
  });
  final int status;
  final String mime, body;
  final Object? thrown;
  final bool redirect, badBody;
  final String location;
  final requests = <Uri>[];
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async {
    requests.add(uri);
    if (thrown != null) throw thrown!;
    return PublicUrlFetchResponse(
      uri: uri,
      statusCode: redirect ? 302 : status,
      body: badBody
          ? Stream.error(const FormatException('PRIVATE RESPONSE BODY'))
          : Stream.value(utf8.encode(body)),
      headerReader: (name) => name == HttpHeaders.contentTypeHeader
          ? mime
          : name == HttpHeaders.locationHeader
          ? location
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
  Future<AgentCapabilityResult> read(
    PublicUrlFetchTransport transport,
    String url, {
    Duration timeout = const Duration(seconds: 30),
  }) =>
      RuntimeWebExtractExecutor(
        contexts: _Contexts(),
        files: _Store.new,
        extractorFactory: (writer) => WebExtractor(
          transport: transport,
          spillWriter: writer,
          totalTimeout: timeout,
        ),
      ).execute(
        AgentCapabilityCall(
          run: _run(),
          name: 'v2_web_extract_url',
          arguments: {'url': url},
          executionScope: null,
        ),
      );

  for (final suffix in [
    '?login_hint=owner@example.com&state=private-state',
    '#access_token=private-access',
    '?code=private-code',
    '?t=private-magic',
  ]) {
    for (final fails in [false, true]) {
      test('fix B1 extract URL privacy $suffix failure=$fails', () async {
        final result = await read(
          _ReadCaseTransport(status: fails ? 404 : 200, body: '<p>Article</p>'),
          'https://example.com/page$suffix',
        );
        expect(result.data['url'], 'https://example.com/page');
        expect(result.data['final_url'], 'https://example.com/page');
        expect(jsonEncode(result.data), isNot(contains('private-')));
        expect(jsonEncode(result.data), isNot(contains('owner@example.com')));
      });
    }
  }
  for (final url in [
    'https://Example.com/page',
    'https://example.com:443/page',
    'https://example.com',
    'https://ru.wikipedia.org/wiki/Би-2',
    'https://example.com/caf%c3%a9',
    'https://пример.рф/путь',
  ]) {
    test('fix S1 extract spelling is not a redirect $url', () async {
      final result = await read(
        _ReadCaseTransport(body: '<p>Article</p>'),
        url,
      );
      expect(result.data['redirected'], false);
    });
  }
  for (final upgrade in [false, true]) {
    test('fix S1 actual extract redirect upgrade=$upgrade', () async {
      final result = await read(
        _RedirectReadTransport(upgrade: upgrade),
        '${upgrade ? 'http' : 'https'}://example.com/start',
      );
      expect(result.data['redirected'], true);
      expect(result.data['final_url'], 'https://example.com/end');
    });
  }
  for (final query in ['', '?id=5']) {
    test('cross-host redirect discloses omitted query $query', () async {
      final transport = _ReadCaseTransport(
        redirect: true,
        location: 'https://news.example/item$query',
      );
      final result = await read(transport, 'https://example.com/start');
      expect(result.data['redirect_url'], 'https://news.example/item');
      expect(result.data['error_type'], 'redirect_permission_required');
      expect(
        result.data['redirect_url_query_omitted'],
        query.isEmpty ? isNull : isTrue,
      );
      expect(transport.requests, hasLength(1));
      expect(jsonEncode(result.data), isNot(contains('?id=5')));
      if (query.isNotEmpty) {
        expect(result.data['recovery'], contains('browser_navigate'));
        expect(result.data['recovery'], contains('original URL'));
      }
    });
  }
  test('fix S4 fragment is removed before fetch', () async {
    final transport = _ReadCaseTransport(body: '<p>Article</p>');
    final result = await read(transport, 'https://example.com/page#section');
    expect(transport.requests.single.hasFragment, false);
    expect(result.hasError, false);
  });
  test('fix N3 redirect without Location has invalid redirect code', () async {
    final result = await read(
      _Transport('text/plain', 'Unread', statusCode: 302),
      'https://example.com/page',
    );
    expect(result.data['error_type'], 'redirect_invalid');
    expect(result.data['stage'], 'redirect');
    expect(result.data['recovery'], isNotEmpty);
  });
  for (final code in [
    'invalid_public_url',
    'no_public_address',
    'connection_target_mismatch',
    'proxy_not_allowed',
    'request_too_large',
    'future_transport_code',
  ]) {
    test('fix S4 transport has typed code $code', () async {
      final result = await read(
        _ReadCaseTransport(thrown: PublicUrlFetchTransportException(code)),
        'https://example.com/page',
      );
      expect(
        result.data['error_type'],
        code == 'invalid_public_url'
            ? 'invalid_url'
            : code == 'future_transport_code'
            ? 'url_fetch_transport_unclassified'
            : code == 'request_too_large'
            ? 'page_too_large'
            : 'url_fetch_$code',
      );
      expect(result.data['stage'], 'request');
      expect(result.data['recovery'], isNotEmpty);
    });
  }
  test('fix S6 uncertain active cache publication stays unknown', () async {
    final result =
        await RuntimeWebExtractExecutor(
          contexts: _Contexts(),
          files: _UncertainStore.new,
          extractorFactory: (writer) => WebExtractor(
            transport: _Transport('text/plain', 'x' * 4000),
            spillWriter: writer,
          ),
        ).execute(
          AgentCapabilityCall(
            run: _run(),
            name: 'v2_web_extract_url',
            arguments: {'url': 'https://example.com/page', 'char_limit': 2000},
            executionScope: null,
          ),
        );
    expect(result.data['outcome_unknown'], true);
    expect(result.data['stage'], 'cache_publication');
    expect(result.data['recovery'], contains('workspace'));
  });
  test('fix S6 plain timeout is retryable without unknown write', () async {
    final result = await read(
      _ReadCaseTransport(thrown: TimeoutException('read')),
      'https://example.com/page',
    );
    expect(result.data['outcome_unknown'], isNot(true));
    expect(result.data['retryable'], true);
    expect(result.data['error_type'], 'deadline_exceeded');
  });
  test('fix S2 S5 long error page retains content and flag', () async {
    final result = await read(
      _ReadCaseTransport(
        body:
            '<title>Site | Page Not Found</title><h1>Not Found</h1>'
            '<div>${'Menu item. ' * 1600}</div>',
      ),
      'https://example.com/page',
    );
    expect(result.data['page_status'], 'error_page');
    expect(result.data['content'], contains('Menu item.'));
    expect(result.data['recovery'], contains('search'));
  });
  final readFailures = <String, (PublicUrlFetchTransport, String, String)>{
    '404': (_ReadCaseTransport(status: 404), 'http_not_found', 'response'),
    '410': (_ReadCaseTransport(status: 410), 'http_gone', 'response'),
    '403': (_ReadCaseTransport(status: 403), 'http_forbidden', 'response'),
    '429': (_ReadCaseTransport(status: 429), 'http_rate_limited', 'response'),
    '500': (_ReadCaseTransport(status: 500), 'http_server_error', 'response'),
    '503': (_ReadCaseTransport(status: 503), 'http_server_error', 'response'),
    'timeout': (
      _ReadCaseTransport(thrown: TimeoutException('PRIVATE RESPONSE BODY')),
      'deadline_exceeded',
      'request',
    ),
    'TLS': (
      _ReadCaseTransport(
        thrown: const HandshakeException('PRIVATE RESPONSE BODY'),
      ),
      'tls_failed',
      'request',
    ),
    'DNS socket': (
      _ReadCaseTransport(
        thrown: const SocketException('PRIVATE RESPONSE BODY'),
      ),
      'network_failed',
      'request',
    ),
    'DNS guard': (
      PublicUrlFetchTransport(
        lookup: (_) async =>
            throw const SocketException('PRIVATE RESPONSE BODY'),
      ),
      'host_unresolved_or_blocked',
      'request',
    ),
    'redirect loop': (
      _ReadCaseTransport(redirect: true),
      'redirect_limit',
      'redirect',
    ),
    'binary type': (
      _ReadCaseTransport(mime: 'image/png'),
      'unsupported_content_type',
      'headers',
    ),
    'binary bytes': (
      _ReadCaseTransport(
        mime: 'text/plain',
        body: '\u0000PRIVATE RESPONSE BODY',
      ),
      'binary_content',
      'decode',
    ),
    'empty': (_ReadCaseTransport(body: ''), 'empty_content', 'html'),
    '200 error': (
      _ReadCaseTransport(
        body:
            '<title>Page Not Found</title><h1>Not Found</h1><p>PRIVATE RESPONSE BODY</p>',
      ),
      'page_not_found',
      'html',
    ),
    'body parser': (
      _ReadCaseTransport(badBody: true),
      'response_format_invalid',
      'body',
    ),
  };
  for (final entry in readFailures.entries) {
    test('safe read failure: ${entry.key}', () async {
      final (transport, code, stage) = entry.value;
      final result =
          await RuntimeWebExtractExecutor(
            contexts: _Contexts(),
            files: _Store.new,
            extractorFactory: (writer) =>
                WebExtractor(transport: transport, spillWriter: writer),
          ).execute(
            AgentCapabilityCall(
              run: _run(),
              name: 'v2_web_extract_url',
              arguments: const {'url': 'https://example.com/page'},
              executionScope: null,
            ),
          );
      expect(result.hasError, entry.key != '200 error');
      expect(result.data['url'], 'https://example.com/page');
      expect(result.data['error_type'], code);
      expect(result.data['stage'], stage);
      expect(result.data['recovery'], isNotEmpty);
      expect(result.data['final_url'], isNotEmpty);
      expect(result.data['redirected'], entry.key == 'redirect loop');
      if (entry.key == '200 error') {
        expect(result.data['page_status'], 'error_page');
        expect(result.data['content'], contains('PRIVATE RESPONSE BODY'));
      } else {
        expect(
          jsonEncode(result.data),
          isNot(contains('PRIVATE RESPONSE BODY')),
        );
      }
      if (entry.key == 'timeout') {
        expect(result.data['status'], 'timedOut');
        expect(result.data['outcome_unknown'], isNot(true));
        expect(result.data['retryable'], true);
      }
    });
  }
  test('successful same URL read reports its true final URL', () async {
    final result =
        await RuntimeWebExtractExecutor(
          contexts: _Contexts(),
          files: _Store.new,
          extractorFactory: (writer) => WebExtractor(
            transport: _Transport('text/plain', 'Read this.'),
            spillWriter: writer,
          ),
        ).execute(
          AgentCapabilityCall(
            run: _run(),
            name: 'v2_web_extract_url',
            arguments: const {'url': 'https://example.com/page'},
            executionScope: null,
          ),
        );
    expect(result.data['final_url'], 'https://example.com/page');
    expect(result.data['redirected'], false);
  });

  for (final parserError in [
    const FormatException('PRIVATE PARSER BODY'),
    StateError('PRIVATE PARSER BODY'),
  ]) {
    test('HTML parser failure is safe: ${parserError.runtimeType}', () async {
      final result =
          await RuntimeWebExtractExecutor(
            contexts: _Contexts(),
            files: _Store.new,
            extractorFactory: (writer) => WebExtractor(
              transport: _Transport('text/html', '<p>PRIVATE PARSER BODY</p>'),
              htmlReader: (html, {baseUri}) => throw parserError,
              spillWriter: writer,
            ),
          ).execute(
            AgentCapabilityCall(
              run: _run(),
              name: 'v2_web_extract_url',
              arguments: const {'url': 'https://example.com/page'},
              executionScope: null,
            ),
          );
      expect(result.hasError, true);
      expect(result.data['url'], 'https://example.com/page');
      expect(
        result.data['error_type'],
        parserError is FormatException
            ? 'response_format_invalid'
            : 'parser_failed',
      );
      expect(result.data['stage'], 'html');
      expect(result.data['recovery'], isNotEmpty);
      expect(jsonEncode(result.data), isNot(contains('PRIVATE PARSER BODY')));
    });
  }
  test('format failure inside extraction keeps its actual stage', () async {
    final result =
        await RuntimeWebExtractExecutor(
          contexts: _Contexts(),
          files: () => _Store(),
          extractorFactory: (writer) => WebExtractor(
            transport: _MalformedHeaderTransport(),
            spillWriter: writer,
          ),
        ).execute(
          AgentCapabilityCall(
            run: _run(),
            name: 'v2_web_extract_url',
            arguments: const {'url': 'https://example.com/page'},
            executionScope: null,
          ),
        );
    expect(result.hasError, true);
    expect(result.data['url'], 'https://example.com/page');
    expect(result.data['error_type'], 'response_format_invalid');
    expect(result.data['stage'], 'headers');
    expect(result.data['error'], contains('browser'));
    expect(jsonEncode(result.data), isNot(contains('private header fixture')));
  });

  test(
    'unexpected format failure keeps source and safe recovery details',
    () async {
      final result =
          await RuntimeWebExtractExecutor(
            contexts: _Contexts(),
            files: () => _Store(),
            extractorFactory: (_) => _MalformedExtractor(),
          ).execute(
            AgentCapabilityCall(
              run: _run(),
              name: 'v2_web_extract_url',
              arguments: const {'url': 'https://example.com/page'},
              executionScope: null,
            ),
          );
      expect(result.hasError, true);
      expect(result.data['url'], 'https://example.com/page');
      expect(result.data['error_type'], 'response_format_invalid');
      expect(result.data['stage'], 'extract');
      expect(result.data['recovery'], contains('browser'));
      expect(
        jsonEncode(result.data),
        isNot(contains('sensitive response fixture')),
      );
    },
  );

  for (final transport in <PublicUrlFetchTransport>[
    _Transport('text/plain', 'unavailable', statusCode: 503),
    _SocketFailureTransport(),
  ]) {
    test(
      'actual fetch failure is a capability failure: ${transport.runtimeType}',
      () async {
        final result =
            await RuntimeWebExtractExecutor(
              contexts: _Contexts(),
              files: () => _Store(),
              extractorFactory: (writer) =>
                  WebExtractor(transport: transport, spillWriter: writer),
            ).execute(
              AgentCapabilityCall(
                run: _run(),
                name: 'v2_web_extract_url',
                arguments: const {'url': 'https://example.com/page'},
                executionScope: null,
              ),
            );
        expect(result.hasError, isTrue);
        expect(result.data['status'], 'error');
        expect(result.data['url'], 'https://example.com/page');
        expect(result.data['error'], isNotEmpty);
        if (transport is _SocketFailureTransport) {
          expect(result.data['error'], contains('Retry this source'));
          expect(result.data['error'], isNot(contains('browser')));
        }
      },
    );
  }

  test(
    'storage errors retain their private cause and exported reason',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result =
          await RuntimeWebExtractExecutor(
            contexts: _Contexts(),
            files: () => _Store(),
            extractorFactory: (_) => _MalformedExtractor(
              error: FileSystemException(
                'PRIVATE_WEB_STORAGE',
                '/PRIVATE_PATH',
                OSError('', Platform.isWindows ? 112 : 28),
              ),
            ),
          ).execute(
            AgentCapabilityCall(
              run: _run(),
              name: 'v2_web_extract_url',
              arguments: const {'url': 'https://example.com/page'},
              executionScope: null,
            ),
          );
      expect(result.faultCode, 'storage_failed');
      expect(result.errorOrigin, 'web_extract.executor.storage.disk_full');
      expect(result.errorCause, contains('PRIVATE_WEB_STORAGE'));
      final logs = lines.join('\n');
      expect(logs, contains('event=tools.url_fetch.degraded'));
      expect(logs, contains('origin=web_extract_executor_storage_disk_full'));
      expect(logs, isNot(contains('PRIVATE')));
      expect(jsonEncode(result.data), isNot(contains('PRIVATE')));
    },
  );
  test('long web page spills full text into /chat/.tool_results', () async {
    final store = _Store();
    final executor = RuntimeWebExtractExecutor(
      contexts: _Contexts(),
      files: () => store,
      extractorFactory: (writer) => WebExtractor(
        transport: _Transport('text/plain', 'a' * 4000),
        spillWriter: writer,
      ),
    );
    final result = await executor.execute(
      AgentCapabilityCall(
        run: _run(),
        name: 'v2_web_extract_url',
        arguments: const {
          'url': 'https://example.com/page',
          'char_limit': 2000,
        },
        executionScope: null,
      ),
    );
    expect(result.data['truncated'], isTrue);
    expect(store.writes.keys.single, startsWith('/chat/.tool_results/'));
    expect(store.writes.values.single.length, 4000);
    expect(result.data['content'], contains('read_file'));
  });

  for (final stop in [true, false]) {
    test(
      'real staged spill joins native/SQL cleanup after ${stop ? 'Stop' : 'deadline'}',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        final root = await Directory.systemTemp.createTemp('web-spill-owner-');
        final db = createTestDatabase();
        final paths = _HeldPaths(root);
        addTearDown(() async {
          if (!paths.release.isCompleted) paths.release.complete();
          await db.close();
          await root.delete(recursive: true);
        });
        await db.customStatement(
          "INSERT INTO conversations (id,title) VALUES (1,'chat')",
        );
        await db.customStatement(
          "INSERT INTO agent_runs (id,conversation_id,title,query,status,sync_id) VALUES (12,1,'run','query','running','native-db-fixture')",
        );
        final store = DriftWorkspaceFileStore(
          db,
          paths,
          legacyProjects: LegacyProjectMountBackend(
            ProjectRepository(db, workspaceStorage: () async => paths),
          ),
        );
        const scope = WorkspaceScopeBinding(conversationId: 1);
        final original = await store.writeText(
          scope,
          WorkspacePath.parse('/home/original.txt'),
          'original history',
          actor: WorkspaceActor.user,
        );
        paths.holding = true;
        final cancelled = Completer<void>();
        var stopped = false;
        void Function()? capturedGuard;
        final deadlineObserved = Completer<void>();
        final executor = RuntimeWebExtractExecutor(
          contexts: _Contexts(),
          files: () => store,
          extractorFactory: (writer) => WebExtractor(
            transport: _Transport('text/plain', 'x' * 4000),
            totalTimeout: const Duration(seconds: 1),
            spillWriter: (name, content, guard) {
              capturedGuard = guard;
              return writer(name, content, guard);
            },
          ),
        );
        var returned = false;
        final running = executor.execute(
          AgentCapabilityCall(
            run: _run(),
            name: 'v2_web_extract_url',
            arguments: const {
              'url': 'https://example.com/page',
              'char_limit': 2000,
            },
            executionScope: null,
            cancellationSignal: cancelled.future,
            isCancelled: () => stopped,
          ),
        );
        final observed = running.then((value) {
          returned = true;
          return value;
        });
        await paths.entered.future;
        expect(
          await File(paths.absolute(paths.candidate!)).readAsString(),
          'x' * 4000,
        );
        if (stop) {
          stopped = true;
          cancelled.complete();
          await Future<void>.delayed(Duration.zero);
        } else {
          final observer = Timer.periodic(const Duration(milliseconds: 10), (
            timer,
          ) {
            try {
              capturedGuard!();
            } on TimeoutException {
              timer.cancel();
              deadlineObserved.complete();
            }
          });
          addTearDown(observer.cancel);
          await deadlineObserved.future;
        }
        expect(
          returned,
          false,
          reason: 'actual candidate publication remains held',
        );
        expect(await db.select(db.workspaceFiles).get(), hasLength(1));
        paths.release.complete();
        final result = await observed;
        expect(result.data['status'], stop ? 'cancelled' : 'timedOut');
        expect(await db.select(db.workspaceFiles).get(), hasLength(1));
        expect(await db.select(db.workspaceFileRevisions).get(), hasLength(1));
        expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
        expect(await File(paths.absolute(paths.candidate!)).exists(), false);
        expect(
          (await store.stat(
            scope,
            WorkspacePath.parse('/home/original.txt'),
          ))!.fileUuid,
          original.fileUuid,
        );
        expect(
          (await store.readText(
            scope,
            WorkspacePath.parse('/home/original.txt'),
          )).text,
          'original history',
        );
      },
    );
  }

  test(
    'guarded real chat Home and migrated project writes retain normal publication',
    () async {
      final root = await Directory.systemTemp.createTemp('web-guarded-normal-');
      final db = createTestDatabase();
      addTearDown(() async {
        await db.close();
        await root.delete(recursive: true);
      });
      await db.customStatement(
        "INSERT INTO conversations (id,title) VALUES (1,'chat')",
      );
      await db.customStatement(
        "INSERT INTO agent_runs (id,conversation_id,title,query,status,sync_id) VALUES (12,1,'run','query','running','native-db-fixture')",
      );
      await db.customStatement(
        "INSERT INTO projects (id,name) VALUES (1,'project')",
      );
      await db.customStatement(
        "INSERT INTO app_data_migrations (migration_key,status) VALUES ('workspace_project_files_v1','completed')",
      );
      final paths = WorkspaceStoragePaths(root);
      final store = DriftWorkspaceFileStore(
        db,
        paths,
        legacyProjects: LegacyProjectMountBackend(
          ProjectRepository(db, workspaceStorage: () async => paths),
        ),
      );
      const scope = WorkspaceScopeBinding(conversationId: 1, projectId: 1);
      var checks = 0;
      for (final mount in ['chat', 'home', 'project']) {
        final path = WorkspacePath.parse('/$mount/guarded.txt');
        await store.writeTextGuarded(
          scope,
          path,
          'kept $mount',
          actor: WorkspaceActor.agent,
          checkCurrent: () {
            checks++;
          },
        );
        expect((await store.readText(scope, path)).text, 'kept $mount');
      }
      expect(checks, greaterThan(3));
      expect(await db.select(db.workspaceFileRevisions).get(), hasLength(3));
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
    },
  );

  test(
    'Stop after real SQL commit joins publication close and discloses settled cache',
    () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final root = await Directory.systemTemp.createTemp(
        'web-spill-committed-',
      );
      final db = createTestDatabase();
      final entered = Completer<void>(),
          release = Completer<void>(),
          cancelled = Completer<void>();
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        await db.close();
        await root.delete(recursive: true);
      });
      await db.customStatement(
        "INSERT INTO conversations (id,title) VALUES (1,'chat')",
      );
      await db.customStatement(
        "INSERT INTO agent_runs (id,conversation_id,title,query,status,sync_id) VALUES (12,1,'run','query','running','native-db-fixture')",
      );
      final paths = WorkspaceStoragePaths(
        root,
        publicationCloser: (lock) async {
          entered.complete();
          await release.future;
          await lock
              .close(); // Join the original native descriptor, not a fake release.
        },
      );
      final store = DriftWorkspaceFileStore(
        db,
        paths,
        legacyProjects: LegacyProjectMountBackend(
          ProjectRepository(db, workspaceStorage: () async => paths),
        ),
      );
      final executor = RuntimeWebExtractExecutor(
        contexts: _Contexts(),
        files: () => store,
        extractorFactory: (writer) => WebExtractor(
          transport: _Transport('text/plain', 'x' * 4000),
          spillWriter: writer,
        ),
      );
      var returned = false;
      final running = executor.execute(
        AgentCapabilityCall(
          run: _run(),
          name: 'v2_web_extract_url',
          arguments: const {
            'url': 'https://example.com/page',
            'char_limit': 2000,
          },
          executionScope: null,
          cancellationSignal: cancelled.future,
        ),
      );
      final observed = running.then((value) {
        returned = true;
        return value;
      });
      await entered.future;
      expect(
        await db.select(db.workspaceFiles).get(),
        hasLength(1),
        reason: 'SQL commit actually joined',
      );
      cancelled.complete();
      await Future<void>.delayed(Duration.zero);
      expect(
        returned,
        false,
        reason: 'real publication lock close still belongs to this writer',
      );
      release.complete();
      final result = await observed;
      expect(result.data['outcome_unknown'], isNull);
      expect(result.data['error_type'], 'cancelled');
      expect(result.data['cancelled'], true);
      final committed = await db.select(db.workspaceFiles).getSingle();
      expect(
        result.data['settled_source_cache'],
        {
          'path': '/chat/${committed.path}',
          'file_uuid': committed.fileUuid,
          'revision': committed.currentRevision,
          'sha256': committed.contentHash,
          'bytes': committed.sizeBytes,
          'verified_readback': false,
        },
        reason:
            'Stop must disclose the actual committed effect, without claiming a readback.',
      );
      expect(
        await store.readBytes(
          const WorkspaceScopeBinding(conversationId: 1),
          WorkspacePath.parse('/chat/${committed.path}'),
        ),
        utf8.encode('x' * 4000),
      );
      expect(await db.select(db.workspaceFileRevisions).get(), hasLength(1));
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
    },
  );

  test('unknown writer refuses spill instead of unguarded fallback', () async {
    final executor = RuntimeWebExtractExecutor(
      contexts: _Contexts(),
      files: () => _UnknownStore(),
      extractorFactory: (writer) => WebExtractor(
        transport: _Transport('text/plain', 'x' * 4000),
        spillWriter: writer,
      ),
    );
    final result = await executor.execute(
      AgentCapabilityCall(
        run: _run(),
        name: 'v2_web_extract_url',
        arguments: const {
          'url': 'https://example.com/page',
          'char_limit': 2000,
        },
        executionScope: null,
      ),
    );
    expect(result.data['status'], 'error');
    expect(result.data['error'], contains('Safe page storage is unavailable'));
    expect(result.data['outcome_unknown'], isNull);
  });

  test(
    'two reads never overwrite an existing user-edited text source cache',
    () async {
      final store = _Store();
      final executor = RuntimeWebExtractExecutor(
        contexts: _Contexts(),
        files: () => store,
        extractorFactory: (writer) => WebExtractor(
          transport: _Transport('text/plain', 'a' * 4000),
          spillWriter: writer,
        ),
      );
      Future<AgentCapabilityResult> invoke() => executor.execute(
        AgentCapabilityCall(
          run: _run(),
          name: 'v2_web_extract_url',
          arguments: const {
            'url': 'https://example.com/page',
            'char_limit': 2000,
          },
          executionScope: null,
        ),
      );
      await invoke();
      final first = store.writes.keys.single;
      store.writes[first] = 'user edit preserved';
      await invoke();
      expect(store.writes[first], 'user edit preserved');
      expect(store.writes, hasLength(2));
    },
  );
  test('PDF never routes to an advertised provider fetch', () async {
    final executor = RuntimeWebExtractExecutor(
      contexts: _Contexts(canFetch: true),
      files: _Store.new,
      extractorFactory: (writer) => WebExtractor(
        transport: _Transport('application/pdf', '%PDF-1.7'),
        spillWriter: writer,
      ),
    );
    final result = await executor.execute(
      AgentCapabilityCall(
        run: _run(),
        name: 'v2_web_extract_url',
        arguments: const {'url': 'https://example.com/file.pdf'},
        executionScope: null,
      ),
    );
    expect(result.data['error_type'], 'pdf_read_unavailable');
    expect(result.data['recovery'], contains('offline PDF reader'));
    expect(jsonEncode(result.data), isNot(contains('openrouter')));
  });

  test('PDF without an offline reader reports typed unavailable', () async {
    final executor = RuntimeWebExtractExecutor(
      contexts: _Contexts(),
      files: _Store.new,
      extractorFactory: (writer) => WebExtractor(
        transport: _Transport('application/pdf', '%PDF-1.7'),
        spillWriter: writer,
      ),
    );
    final result = await executor.execute(
      AgentCapabilityCall(
        run: _run(),
        name: 'v2_web_extract_url',
        arguments: const {'url': 'https://example.com/file.pdf'},
        executionScope: null,
      ),
    );
    expect(result.data['error_type'], 'pdf_read_unavailable');
  });

  test('a page without readable text reaches the model as empty', () async {
    final executor = RuntimeWebExtractExecutor(
      contexts: _Contexts(),
      files: _Store.new,
      extractorFactory: (writer) => WebExtractor(
        transport: _Transport(
          'text/html',
          '<html><head>${'<script src="/app.js"></script>' * 200}</head>'
              '<body><div id="root"></div></body></html>',
        ),
        spillWriter: writer,
      ),
    );
    final result = await executor.execute(
      AgentCapabilityCall(
        run: _run(),
        name: 'v2_web_extract_url',
        arguments: const {'url': 'https://example.com/app'},
        executionScope: null,
      ),
    );
    expect(result.data['status'], 'empty');
    expect(result.data['content'], '');
    expect(result.data['error'], contains('JavaScript'));
  });
  test(
    'run cancellation reaches the extractor and returns a cancelled tool outcome',
    () async {
      final entered = Completer<void>();
      final cancelled = Completer<void>();
      var subscriptionCancelled = false;
      final body = StreamController<List<int>>(
        onListen: () {
          entered.complete();
        },
        onCancel: () {
          subscriptionCancelled = true;
        },
      );
      addTearDown(body.close);
      final transport = _StreamingTransport(body.stream);
      final executor = RuntimeWebExtractExecutor(
        contexts: _Contexts(),
        files: _Store.new,
        extractorFactory: (writer) =>
            WebExtractor(transport: transport, spillWriter: writer),
      );
      final run = executor.execute(
        AgentCapabilityCall(
          run: _run(),
          name: 'v2_web_extract_url',
          arguments: const {'url': 'https://example.com/stalled'},
          executionScope: null,
          cancellationSignal: cancelled.future,
        ),
      );
      await entered.future;
      cancelled.complete();
      final result = await run.timeout(const Duration(milliseconds: 200));
      expect(result.data['cancelled'], true);
      expect(result.data['error_type'], 'cancelled');
      expect(result.data['recovery'], contains('user'));
      expect(transport.closed, true);
      expect(subscriptionCancelled, true);
    },
  );
}

class _RedirectReadTransport extends PublicUrlFetchTransport {
  _RedirectReadTransport({required this.upgrade});
  final bool upgrade;
  @override
  Future<PublicUrlFetchResponse> get(
    Uri uri, {
    Future<void>? cancellationSignal,
  }) async => PublicUrlFetchResponse(
    uri: uri,
    statusCode: uri.path == '/start' ? 302 : 200,
    body: Stream.value(utf8.encode('Article')),
    headerReader: (name) => name == HttpHeaders.locationHeader
        ? (upgrade ? 'https://example.com/end' : '/end?day=2')
        : name == HttpHeaders.contentTypeHeader
        ? 'text/plain'
        : null,
    close: () {},
  );
}
