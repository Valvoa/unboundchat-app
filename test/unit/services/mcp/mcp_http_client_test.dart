// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/mcp/mcp_http_client.dart';

/// The real dart:io client. A test binding, once initialized, would answer
/// every request with a fake 400 and hide what the client did.
final class _LoopbackHttp extends HttpOverrides {}

Future<T> _loopback<T>(Future<T> Function() body) =>
    HttpOverrides.runWithHttpOverrides(body, _LoopbackHttp());

/// Failure rows carry an error code; successful requests log none.
List<String> _failureRows(List<String> lines) =>
    lines.where((line) => line.contains('errorCode=')).toList();

void main() {
  late HttpServer server;
  final methods = <String>[];
  final seenHeaders = <String, String?>{};
  Completer<void>? handshakeStarted;
  Completer<void>? handshakeRelease;
  Completer<void>? streamStarted;
  Completer<void>? streamRelease;
  Duration? pageDelay;
  Map<String, dynamic>? listSchema;
  String? listDescription;
  List<Map<String, dynamic>>? listEntries;
  var paginate = true;
  int? listStatus;
  var handshakeVersion = '2025-06-18';
  String? rpcErrorMethod;
  var rpcErrorCode = -32602;

  setUp(() async {
    methods.clear();
    seenHeaders.clear();
    handshakeStarted = null;
    handshakeRelease = null;
    streamStarted = null;
    streamRelease = null;
    pageDelay = null;
    listSchema = null;
    listDescription = null;
    listEntries = null;
    paginate = true;
    listStatus = null;
    handshakeVersion = '2025-06-18';
    rpcErrorMethod = null;
    rpcErrorCode = -32602;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      final rpc = jsonDecode(body) as Map<String, dynamic>;
      final method = rpc['method'] as String;
      methods.add(method);
      seenHeaders[method] = request.headers.value('mcp-session-id');
      request.response.headers.set('mcp-session-id', 'session-1');
      if (method == rpcErrorMethod) {
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': rpc['id'],
            'error': {'code': rpcErrorCode, 'message': 'private-server-text'},
          }),
        );
      } else if (method == 'initialize') {
        handshakeStarted?.complete();
        await handshakeRelease?.future;
        expect(request.headers.value('accept'), contains('text/event-stream'));
        expect(rpc['params']['clientInfo']['name'], 'UnboundChat');
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': rpc['id'],
            'result': {
              'protocolVersion': handshakeVersion,
              'capabilities': {},
              'serverInfo': {'name': 'Test', 'version': '1'},
            },
          }),
        );
      } else if (method == 'notifications/initialized') {
        request.response.statusCode = 202;
      } else if (method == 'tools/list') {
        if (listStatus != null) {
          request.response.statusCode = listStatus!;
          request.response.write('<html>private-gateway-page</html>');
          await request.response.close();
          return;
        }
        if (pageDelay != null) await Future<void>.delayed(pageDelay!);
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
        );
        request.response.write(
          'data: ${jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/message'})}\n\n',
        );
        request.response.write(
          'data: ${jsonEncode({
            'jsonrpc': '2.0',
            'id': rpc['id'],
            'result': {
              'tools': listEntries ?? [
                    {
                      'name': rpc['params']?['cursor'] == null ? 'first' : 'second',
                      'inputSchema': listSchema ?? {'type': 'object'},
                      'description': listDescription ?? '',
                      'annotations': {'readOnlyHint': true},
                    },
                  ],
              if (paginate && rpc['params']?['cursor'] == null) 'nextCursor': 'next',
            },
          })}\n\n',
        );
      } else if (method == 'tools/call') {
        final toolName = rpc['params']['name'];
        if (toolName == 'auth') {
          request.response.statusCode = 401;
          await request.response.close();
          return;
        }
        if (toolName == 'reset') {
          final socket = await request.response.detachSocket(
            writeHeaders: false,
          );
          socket.destroy();
          return;
        }
        if (toolName == 'stream') {
          request.response.headers.contentType = ContentType.json;
          request.response.write('{');
          await request.response.flush();
          streamStarted?.complete();
          await streamRelease?.future;
          await request.response.close();
          return;
        }
        if (toolName == 'server_request') {
          // A server-to-client ping that happens to reuse our request id
          // arrives on the same stream before the real response.
          request.response.headers.contentType = ContentType(
            'text',
            'event-stream',
          );
          request.response.write(
            'data: ${jsonEncode({'jsonrpc': '2.0', 'id': rpc['id'], 'method': 'ping'})}\n\n',
          );
          request.response.write(
            'data: ${jsonEncode({
              'jsonrpc': '2.0',
              'id': rpc['id'],
              'result': {
                'content': [
                  {'type': 'text', 'text': 'ok'},
                ],
              },
            })}\n\n',
          );
          await request.response.close();
          return;
        }
        if (toolName == 'slow') {
          await Future<void>.delayed(const Duration(milliseconds: 200));
        }
        if (toolName == 'malformed' || toolName == 'mismatch') {
          request.response.headers.contentType = ContentType.json;
          request.response.write(
            toolName == 'malformed'
                ? '{broken'
                : jsonEncode({'jsonrpc': '2.0', 'id': -1, 'result': {}}),
          );
          await request.response.close();
          return;
        }
        if (toolName == 'huge') {
          request.response.write('x' * (McpHttpClient.maxResponseBytes + 1));
          await request.response.close();
          return;
        }
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'jsonrpc': '2.0',
            'id': rpc['id'],
            'result': {
              'isError': true,
              'content': [
                {'type': 'text', 'text': 'bad'},
              ],
            },
          }),
        );
      }
      await request.response.close();
    });
  });

  tearDown(() async => server.close(force: true));

  test('handshake carries session and reads paginated SSE tools', () async {
    final client = McpHttpClient(
      Uri.parse('http://127.0.0.1:${server.port}/mcp'),
    );
    final tools = await client.listTools();
    expect(tools.map((tool) => tool.name), ['first', 'second']);
    expect(methods, [
      'initialize',
      'notifications/initialized',
      'tools/list',
      'tools/list',
    ]);
    expect(seenHeaders['tools/list'], 'session-1');
    await client.close();
  });

  test('isError tool result has a stable error code', () async {
    final client = McpHttpClient(
      Uri.parse('http://127.0.0.1:${server.port}/mcp'),
    );
    await expectLater(
      client.callTool('bad', {}),
      throwsA(
        isA<McpException>().having(
          (error) => error.code,
          'code',
          'mcp_tool_error',
        ),
      ),
    );
    await client.close();
  });

  test('401 gives an OAuth hint without returning server content', () async {
    final client = McpHttpClient(
      Uri.parse('http://127.0.0.1:${server.port}/mcp'),
    );
    await expectLater(
      client.callTool('auth', {}),
      throwsA(
        isA<McpException>()
            .having((error) => error.code, 'code', 'mcp_auth_failed')
            .having((error) => error.hint, 'hint', contains('OAuth')),
      ),
    );
    await client.close();
  });

  test('reply beyond two megabytes is refused', () async {
    final client = McpHttpClient(
      Uri.parse('http://127.0.0.1:${server.port}/mcp'),
    );
    await expectLater(
      client.callTool('huge', {}),
      throwsA(
        isA<McpException>().having(
          (error) => error.code,
          'code',
          'mcp_protocol_error',
        ),
      ),
    );
    await client.close();
  });

  test('timeout leaves remote outcome unknown', () async {
    final client = McpHttpClient(
      Uri.parse('http://127.0.0.1:${server.port}/mcp'),
      callTimeout: const Duration(milliseconds: 70),
    );
    await client.initialize();
    await expectLater(
      client.callTool('slow', {}),
      throwsA(
        isA<McpException>().having(
          (error) => error.outcomeUnknown,
          'unknown',
          isTrue,
        ),
      ),
    );
    await client.close();
  });
  test(
    'Stop during initialize prevents the initialized and tool sends',
    () async {
      handshakeStarted = Completer<void>();
      handshakeRelease = Completer<void>();
      final stop = Completer<void>();
      final client = McpHttpClient(
        Uri.parse('http://127.0.0.1:${server.port}/mcp'),
        isCancelled: () => stop.isCompleted,
        cancellationSignal: stop.future,
      );
      addTearDown(client.close);
      final call = client.callTool('side-effect', {});
      final assertion = expectLater(
        call,
        throwsA(
          isA<McpException>()
              .having(
                (error) => error.code,
                'code',
                'agent_capability_cancelled',
              )
              .having((error) => error.outcomeUnknown, 'unknown', isFalse),
        ),
      );
      await handshakeStarted!.future;
      stop.complete();
      await assertion.timeout(const Duration(seconds: 2));
      handshakeRelease!.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(methods, ['initialize']);
    },
  );

  test('Stop closes an incomplete body and preserves unknown effect', () async {
    streamStarted = Completer<void>();
    streamRelease = Completer<void>();
    final stop = Completer<void>();
    final client = McpHttpClient(
      Uri.parse('http://127.0.0.1:${server.port}/mcp'),
      cancellationSignal: stop.future,
    );
    addTearDown(client.close);
    final call = client.callTool('stream', {});
    final assertion = expectLater(
      call,
      throwsA(
        isA<McpException>()
            .having((error) => error.code, 'code', 'agent_capability_cancelled')
            .having((error) => error.outcomeUnknown, 'unknown', isTrue),
      ),
    );
    await streamStarted!.future;
    stop.complete();
    await assertion.timeout(const Duration(seconds: 2));
    streamRelease!.complete();
    expect(methods.where((method) => method == 'tools/call'), hasLength(1));
  });

  test('authority is checked again immediately after handshake', () async {
    var admitted = true;
    final client = McpHttpClient(
      Uri.parse('http://127.0.0.1:${server.port}/mcp'),
      beforeSend: () {
        if (!admitted) {
          throw const McpException('agent_capability_cancelled', 'Revoked');
        }
      },
    );
    addTearDown(client.close);
    await client.initialize();
    admitted = false;
    await expectLater(
      client.callTool('side-effect', {}),
      throwsA(isA<McpException>()),
    );
    expect(methods, ['initialize', 'notifications/initialized']);
  });
  for (final name in ['malformed', 'mismatch', 'huge', 'reset']) {
    test(
      '$name response after dispatch preserves unknown remote outcome',
      () async {
        final client = McpHttpClient(
          Uri.parse('http://127.0.0.1:${server.port}/mcp'),
        );
        addTearDown(client.close);
        await expectLater(
          client.callTool(name, {}),
          throwsA(
            isA<McpException>().having(
              (error) => error.outcomeUnknown,
              'unknown',
              isTrue,
            ),
          ),
        );
        expect(methods.where((method) => method == 'tools/call'), hasLength(1));
      },
    );
  }

  test('paginated catalogue is bounded by aggregate bytes', () async {
    final client = McpHttpClient(
      Uri.parse('http://127.0.0.1:${server.port}/mcp'),
      maxCatalogBytes: 350,
    );
    addTearDown(client.close);
    await expectLater(
      client.listTools(),
      throwsA(
        isA<McpException>().having(
          (error) => error.hint,
          'hint',
          contains('total byte limit'),
        ),
      ),
    );
  });
  test(
    'omitted annotations cannot exceed the canonical cached byte budget',
    () async {
      listEntries = [
        for (var index = 0; index < 20; index++)
          {'name': 'tool_$index', 'inputSchema': <String, dynamic>{}},
      ];
      paginate = false;
      final wire =
          'data: ${jsonEncode({'jsonrpc': '2.0', 'method': 'notifications/message'})}\n\n'
          'data: ${jsonEncode({
            'jsonrpc': '2.0',
            'id': 2,
            'result': {'tools': listEntries},
          })}\n\n';
      final budget = utf8.encode(wire).length + 1;
      final canonical = utf8
          .encode(
            jsonEncode(
              listEntries!
                  .map((entry) => McpTool.fromJson(entry).toJson())
                  .toList(),
            ),
          )
          .length;
      expect(canonical, greaterThan(budget));
      final client = McpHttpClient(
        Uri.parse('http://127.0.0.1:${server.port}/mcp'),
        maxCatalogBytes: budget,
      );
      addTearDown(client.close);
      // Exclude handshake bytes to isolate canonical growth from wire limits.
      await client.initialize();
      await expectLater(
        client.listTools(),
        throwsA(
          isA<McpException>().having(
            (error) => error.hint,
            'hint',
            contains('cached byte limit'),
          ),
        ),
      );
      expect(methods.where((method) => method == 'tools/list'), hasLength(1));
    },
  );

  test(
    'catalogue rejects tool overflow rather than silently truncating',
    () async {
      final client = McpHttpClient(
        Uri.parse('http://127.0.0.1:${server.port}/mcp'),
        maxCatalogTools: 1,
      );
      addTearDown(client.close);
      await expectLater(
        client.listTools(),
        throwsA(
          isA<McpException>().having(
            (error) => error.hint,
            'hint',
            contains('tool or schema limit'),
          ),
        ),
      );
      expect(methods.where((method) => method == 'tools/list'), hasLength(2));
    },
  );

  test('catalogue rejects oversized individual schemas', () async {
    final client = McpHttpClient(
      Uri.parse('http://127.0.0.1:${server.port}/mcp'),
      maxToolSchemaBytes: 2,
    );
    addTearDown(client.close);
    await expectLater(
      client.listTools(),
      throwsA(
        isA<McpException>().having(
          (error) => error.hint,
          'hint',
          contains('tool or schema limit'),
        ),
      ),
    );
    expect(methods.where((method) => method == 'tools/list'), hasLength(1));
  });

  test(
    'catalogue deadline covers all pages and closes its request owner',
    () async {
      pageDelay = const Duration(milliseconds: 90);
      final client = McpHttpClient(
        Uri.parse('http://127.0.0.1:${server.port}/mcp'),
        callTimeout: const Duration(seconds: 2),
        discoveryTimeout: const Duration(milliseconds: 140),
      );
      addTearDown(client.close);
      await expectLater(
        client.listTools(),
        throwsA(
          isA<McpException>()
              .having((error) => error.hint, 'hint', contains('deadline'))
              .having((error) => error.outcomeUnknown, 'unknown', isFalse),
        ),
      );
      final count = methods.length;
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(methods, hasLength(count));
    },
  );
  test('catalogue rejects deep schemas and oversized descriptions', () async {
    listSchema = {
      'properties': {
        'nested': {'type': 'string'},
      },
    };
    final depthClient = McpHttpClient(
      Uri.parse('http://127.0.0.1:${server.port}/mcp'),
      maxSchemaDepth: 2,
    );
    addTearDown(depthClient.close);
    await expectLater(depthClient.listTools(), throwsA(isA<McpException>()));
    listSchema = null;
    listDescription = 'large description';
    final descriptionClient = McpHttpClient(
      Uri.parse('http://127.0.0.1:${server.port}/mcp'),
      maxDescriptionChars: 4,
    );
    addTearDown(descriptionClient.close);
    await expectLater(
      descriptionClient.listTools(),
      throwsA(isA<McpException>()),
    );
  });

  group('one report per failure, honest codes', () {
    late List<String> lines;
    setUp(() {
      lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
    });
    tearDown(AppLogger.instance.clearSessionSink);

    McpHttpClient client({Duration? callTimeout}) {
      final client = McpHttpClient(
        Uri.parse('http://127.0.0.1:${server.port}/mcp'),
        callTimeout: callTimeout ?? const Duration(seconds: 60),
      );
      addTearDown(client.close);
      return client;
    }

    test('502 on tools/list is one unreachable row', () async {
      listStatus = 502;
      await _loopback(() async {
        await expectLater(
          client().listTools(),
          throwsA(
            isA<McpException>()
                .having((error) => error.code, 'code', 'mcp_unreachable')
                .having((error) => error.reason, 'reason', 'http_5xx'),
          ),
        );
      });
      final rows = _failureRows(lines);
      expect(rows, hasLength(1), reason: rows.join('\n'));
      expect(rows.single, contains('errorCode=mcp_unreachable'));
      expect(rows.single, contains('reason=http_5xx'));
      expect(rows.single, isNot(contains('private-gateway-page')));
    });

    for (final (status, code, reason) in [
      (503, 'mcp_unreachable', 'http_5xx'),
      (504, 'mcp_unreachable', 'http_5xx'),
      (408, 'mcp_unreachable', 'http_408'),
      (429, 'mcp_unreachable', 'http_429'),
      (404, 'mcp_protocol_error', 'http_4xx'),
      (405, 'mcp_protocol_error', 'http_4xx'),
      (302, 'mcp_protocol_error', 'http_3xx'),
    ]) {
      test('HTTP $status on tools/list is $code ($reason)', () async {
        listStatus = status;
        await _loopback(() async {
          await expectLater(
            client().listTools(),
            throwsA(
              isA<McpException>()
                  .having((error) => error.code, 'code', code)
                  .having((error) => error.reason, 'reason', reason),
            ),
          );
        });
        expect(_failureRows(lines), hasLength(1));
      });
    }

    test(
      'invalid params on tools/call is a tool error with a known outcome',
      () async {
        rpcErrorMethod = 'tools/call';
        await _loopback(() async {
          await expectLater(
            client().callTool('lookup', {'bad': true}),
            throwsA(
              isA<McpException>()
                  .having((error) => error.code, 'code', 'mcp_tool_error')
                  .having((error) => error.reason, 'reason', 'jsonrpc_error')
                  .having((error) => error.outcomeUnknown, 'unknown', isFalse)
                  .having(
                    (error) => error.hint,
                    'hint',
                    isNot(contains('private-server-text')),
                  ),
            ),
          );
        });
        final rows = _failureRows(lines);
        expect(rows, hasLength(1), reason: rows.join('\n'));
        expect(rows.single, contains('errorCode=mcp_tool_error'));
        expect(rows.single, contains('reason=jsonrpc_error'));
      },
    );

    test(
      'an internal error on tools/call leaves the remote effect unknown',
      () async {
        rpcErrorMethod = 'tools/call';
        rpcErrorCode = -32603;
        await _loopback(() async {
          await expectLater(
            client().callTool('lookup', {}),
            throwsA(
              isA<McpException>()
                  .having((error) => error.code, 'code', 'mcp_tool_error')
                  .having((error) => error.outcomeUnknown, 'unknown', isTrue)
                  .having((error) => error.hint, 'hint', contains('unknown')),
            ),
          );
        });
      },
    );

    test('a JSON-RPC error on initialize stays a protocol error', () async {
      rpcErrorMethod = 'initialize';
      await _loopback(() async {
        await expectLater(
          client().listTools(),
          throwsA(
            isA<McpException>()
                .having((error) => error.code, 'code', 'mcp_protocol_error')
                .having((error) => error.reason, 'reason', 'jsonrpc_error'),
          ),
        );
      });
      expect(_failureRows(lines), hasLength(1));
    });

    test('an unsupported protocol version is one handshake row', () async {
      handshakeVersion = '2025-03-26';
      await _loopback(() async {
        await expectLater(
          client().listTools(),
          throwsA(
            isA<McpException>()
                .having((error) => error.code, 'code', 'mcp_protocol_error')
                .having((error) => error.reason, 'reason', 'handshake_version'),
          ),
        );
      });
      final rows = _failureRows(lines);
      expect(rows, hasLength(1), reason: rows.join('\n'));
      expect(rows.single, contains('reason=handshake_version'));
      expect(methods, ['initialize']);
    });

    test('a request deadline in discovery is one timeout row', () async {
      pageDelay = const Duration(milliseconds: 300);
      await _loopback(() async {
        await expectLater(
          client(callTimeout: const Duration(milliseconds: 80)).listTools(),
          throwsA(
            isA<McpException>()
                .having((error) => error.code, 'code', 'mcp_unreachable')
                .having((error) => error.outcomeUnknown, 'unknown', isFalse),
          ),
        );
      });
      final rows = _failureRows(lines);
      expect(rows, hasLength(1), reason: rows.join('\n'));
      expect(
        rows.single,
        contains('event=${LogEvents.apiHttpRequestTimedOut.id} '),
      );
      expect(rows.single, contains('timedOut=true'));
    });

    test('a server request reusing our id is not taken as the reply', () async {
      final result = await _loopback(
        () => client().callTool('server_request', {}),
      );
      expect(result['content'], [
        {'type': 'text', 'text': 'ok'},
      ]);
      expect(_failureRows(lines), isEmpty);
    });
  });
}
