// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../api/api_logging_interceptor.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// A remote MCP tool advertised by a trusted, user-configured server.
final class McpTool {
  const McpTool({
    required this.name,
    required this.description,
    required this.inputSchema,
    required this.readOnlyHint,
    required this.destructiveHint,
  });

  final String name;
  final String description;
  final Map<String, dynamic> inputSchema;
  final bool readOnlyHint;
  final bool destructiveHint;

  factory McpTool.fromJson(Map<String, dynamic> json) {
    final annotations = json['annotations'];
    final hints = annotations is Map ? annotations : const <String, dynamic>{};
    final schema = json['inputSchema'];
    return McpTool(
      name: json['name'] is String ? json['name'] as String : '',
      description: json['description'] is String
          ? json['description'] as String
          : '',
      inputSchema: schema is Map<String, dynamic> ? schema : const {},
      readOnlyHint: hints['readOnlyHint'] == true,
      destructiveHint: hints['destructiveHint'] == true,
    );
  }

  Map<String, dynamic> toJson() => {
    'name': name,
    'description': description,
    'inputSchema': inputSchema,
    'annotations': {
      'readOnlyHint': readOnlyHint,
      'destructiveHint': destructiveHint,
    },
  };
}

/// Stable, safe error returned to settings and agent callers.
final class McpException with LoggableError implements Exception {
  const McpException(
    this.code,
    this.hint, {
    this.outcomeUnknown = false,
    this.reason,
  });

  final String code;
  final String hint;
  final bool outcomeUnknown;

  /// Fixed cause token, such as `http_5xx`; never server content.
  final String? reason;

  @override
  String get errorCode => code;

  @override
  Map<String, LogValue> get fields => {
    if (reason case final reason?) 'reason': LogValue.token(reason),
  };

  @override
  String toString() => hint;
}

/// JSON-RPC 2.0 over the June 18, 2025 MCP Streamable HTTP specification.
final class McpHttpClient {
  McpHttpClient(
    this.url, {
    this.bearerToken,
    String clientVersion = '1',
    Duration connectTimeout = const Duration(seconds: 10),
    this.callTimeout = const Duration(seconds: 60),
    Dio? dio,
    this.isCancelled,
    Future<void>? cancellationSignal,
    this.beforeSend,
    this.discoveryTimeout = const Duration(seconds: 60),
    this.maxCatalogBytes = defaultMaxCatalogBytes,
    this.maxCatalogTools = defaultMaxCatalogTools,
    this.maxToolSchemaBytes = defaultMaxToolSchemaBytes,
    this.maxSchemaDepth = defaultMaxSchemaDepth,
    this.maxDescriptionChars = defaultMaxDescriptionChars,
  }) : _version = clientVersion,
       _dio = dio ?? Dio(BaseOptions(connectTimeout: connectTimeout)) {
    ApiLoggingInterceptor.attachTo(_dio);
    cancellationSignal?.then((_) {
      if (!_closed) cancel();
    });
  }

  static const protocolVersion = '2025-06-18';
  static const _unknownResultHint =
      'The remote tool result is unknown. Verify it before retrying.';
  static const maxResponseBytes = 2 * 1024 * 1024;
  static const defaultMaxCatalogBytes = 8 * 1024 * 1024;
  static const defaultMaxCatalogTools = 1000;
  static const defaultMaxToolSchemaBytes = 64 * 1024;
  static const defaultMaxSchemaDepth = 32;
  static const defaultMaxDescriptionChars = 16000;

  /// Old persisted or caller-supplied catalogues obey the same default bounds.
  static bool isSafeCachedCatalog(List<McpTool> tools) {
    if (tools.length > defaultMaxCatalogTools) return false;
    var bytes = 2;
    for (final tool in tools) {
      if (tool.name.isEmpty ||
          tool.name.length > 256 ||
          tool.description.length > defaultMaxDescriptionChars ||
          !_schemaWithinDepth(tool.inputSchema, defaultMaxSchemaDepth) ||
          utf8.encode(jsonEncode(tool.inputSchema)).length >
              defaultMaxToolSchemaBytes) {
        return false;
      }
      bytes += utf8.encode(jsonEncode(tool.toJson())).length + 1;
      if (bytes > defaultMaxCatalogBytes) return false;
    }
    return true;
  }

  final Uri url;
  final String? bearerToken;
  final Duration callTimeout;
  final Duration discoveryTimeout;
  final int maxCatalogBytes;
  final int maxCatalogTools;
  final int maxToolSchemaBytes;
  final int maxSchemaDepth;
  final int maxDescriptionChars;
  int _catalogBytes = 0;
  bool _discovering = false;
  final String _version;
  final Dio _dio;
  String? _sessionId;
  String? _negotiatedVersion;
  int _nextId = 0;
  bool _initialized = false;
  final bool Function()? isCancelled;
  final void Function()? beforeSend;
  final _cancelToken = CancelToken();
  final _cancelled = Completer<void>();
  bool _closed = false;
  bool _toolDispatched = false;
  McpException? _abortFailure;

  /// Revokes this request owner, including any handshake or response body.
  void cancel([McpException? failure]) {
    _abortFailure ??= failure;
    if (_cancelled.isCompleted) return;
    _cancelled.complete();
    _cancelToken.cancel('MCP request cancelled');
    _dio.close(force: true);
  }

  McpException _cancellationError() =>
      _abortFailure ??
      McpException(
        AppErrorCode.agentCapabilityCancelled,
        _toolDispatched
            ? 'The MCP call was cancelled. Its remote result is unknown.'
            : 'The MCP request was cancelled before tool dispatch.',
        outcomeUnknown: _toolDispatched,
      );

  void _checkAdmission() {
    if (_closed || _cancelled.isCompleted || isCancelled?.call() == true) {
      cancel();
      throw _cancellationError();
    }
    beforeSend?.call();
  }

  Future<void> initialize() async {
    if (_initialized) return;
    final result = await _rpc('initialize', {
      'protocolVersion': protocolVersion,
      'capabilities': <String, dynamic>{},
      'clientInfo': {'name': 'UnboundChat', 'version': _version},
    });
    if (result['protocolVersion'] != protocolVersion) {
      throw const McpException(
        AppErrorCode.mcpProtocolError,
        'The MCP server sent an invalid handshake.',
        reason: 'handshake_version',
      );
    }
    if (result['capabilities'] is! Map || result['serverInfo'] is! Map) {
      throw const McpException(
        AppErrorCode.mcpProtocolError,
        'The MCP server sent an invalid handshake.',
      );
    }
    _negotiatedVersion = result['protocolVersion'] as String;
    await _rpc('notifications/initialized', null, notification: true);
    _initialized = true;
  }

  Future<List<McpTool>> listTools() async {
    _discovering = true;
    _catalogBytes = 0;
    try {
      // The one reporting boundary of a discovery: its requests stay silent
      // (see [_rpc]), so one failed discovery logs exactly one row here.
      return await bounded(
        _discoverTools(),
        within: discoveryTimeout,
        onTimeout: LogEvents.apiHttpRequestTimedOut,
      );
    } on TimeoutException {
      cancel();
      throw const McpException(
        AppErrorCode.mcpUnreachable,
        'The MCP catalogue did not finish before its deadline.',
      );
    } finally {
      _discovering = false;
    }
  }

  Future<List<McpTool>> _discoverTools() async {
    await initialize();
    final tools = <McpTool>[];
    var cachedBytes = 2;
    final cursors = <String>{};
    String? cursor;
    do {
      final result = await _rpc('tools/list', {'cursor': ?cursor});
      final entries = result['tools'];
      if (entries is! List) {
        throw const McpException(
          AppErrorCode.mcpProtocolError,
          'The MCP server sent an invalid tool list.',
        );
      }
      for (final entry in entries) {
        if (entry is! Map<String, dynamic>) {
          throw const McpException(
            AppErrorCode.mcpProtocolError,
            'The MCP server sent an invalid tool.',
          );
        }
        final tool = McpTool.fromJson(entry);
        if (tool.name.isEmpty) {
          throw const McpException(
            AppErrorCode.mcpProtocolError,
            'The MCP server sent a tool without a name.',
          );
        }
        if (tools.length >= maxCatalogTools ||
            tool.name.length > 256 ||
            tool.description.length > maxDescriptionChars ||
            !_schemaWithinDepth(tool.inputSchema, maxSchemaDepth) ||
            utf8.encode(jsonEncode(tool.inputSchema)).length >
                maxToolSchemaBytes) {
          throw const McpException(
            AppErrorCode.mcpProtocolError,
            'The MCP catalogue exceeds its tool or schema limit.',
          );
        }
        // Canonical storage adds default annotation fields omitted on the wire.
        // Bound it incrementally as well as the response stream so an admitted
        // catalogue remains readable after persistence and reconstruction.
        cachedBytes += utf8.encode(jsonEncode(tool.toJson())).length + 1;
        if (cachedBytes > maxCatalogBytes) {
          throw const McpException(
            AppErrorCode.mcpProtocolError,
            'The MCP catalogue exceeds its cached byte limit.',
          );
        }
        tools.add(tool);
      }
      final next = result['nextCursor'];
      cursor = next is String && next.isNotEmpty ? next : null;
      if (cursor != null && (!cursors.add(cursor) || cursors.length > 100)) {
        throw const McpException(
          AppErrorCode.mcpProtocolError,
          'The MCP server repeated its tool list cursor.',
        );
      }
    } while (cursor != null);
    return tools;
  }

  static bool _schemaWithinDepth(Map<String, dynamic> schema, int maxDepth) {
    final pending = <(Object?, int)>[(schema, 1)];
    while (pending.isNotEmpty) {
      final (value, depth) = pending.removeLast();
      if (depth > maxDepth) return false;
      if (value is Map) {
        for (final child in value.values) {
          if (child is Map || child is List) pending.add((child, depth + 1));
        }
      } else if (value is List) {
        for (final child in value) {
          if (child is Map || child is List) pending.add((child, depth + 1));
        }
      }
    }
    return true;
  }

  Future<Map<String, dynamic>> callTool(
    String name,
    Map<String, dynamic> arguments,
  ) async {
    await initialize();
    final result = await _rpc('tools/call', {
      'name': name,
      'arguments': arguments,
    });
    if (result['isError'] == true) {
      throw const McpException(
        AppErrorCode.mcpToolError,
        'The MCP tool reported an error.',
      );
    }
    return result;
  }

  Future<Map<String, dynamic>> _rpc(
    String method,
    Map<String, dynamic>? params, {
    bool notification = false,
  }) async {
    final id = notification ? null : ++_nextId;
    final request = <String, dynamic>{
      'jsonrpc': '2.0',
      'id': ?id,
      'method': method,
      'params': ?params,
    };
    final reply = Future.any([
      _postSafely(request, id: id, notification: notification),
      _cancelled.future.then<Map<String, dynamic>>(
        (_) => throw _cancellationError(),
      ),
    ]);
    try {
      // A discovery request is reported by [listTools], so a failure there
      // logs once rather than once per nested layer.
      return await (_discovering
          ? reply.timeout(callTimeout)
          : bounded(
              reply,
              within: callTimeout,
              onTimeout: LogEvents.apiHttpRequestTimedOut,
            ));
    } on McpException catch (error) {
      if (_toolDispatched &&
          !error.outcomeUnknown &&
          error.code != AppErrorCode.mcpAuthFailed &&
          error.code != AppErrorCode.mcpToolError) {
        throw McpException(
          error.code,
          '${error.hint} $_unknownResultHint',
          outcomeUnknown: true,
          reason: error.reason,
        );
      }
      rethrow;
    } on TimeoutException {
      cancel();
      // listTools reports this deadline as a timeout before converting it.
      if (_discovering) rethrow;
      throw McpException(
        AppErrorCode.mcpUnreachable,
        'The MCP server did not reply in time.',
        outcomeUnknown: _toolDispatched,
      );
    }
  }

  Future<Map<String, dynamic>> _postSafely(
    Map<String, dynamic> request, {
    required int? id,
    required bool notification,
  }) async {
    try {
      return await _post(request, id: id, notification: notification);
    } on DioException catch (error) {
      if (_cancelled.isCompleted || error.type == DioExceptionType.cancel) {
        throw _cancellationError();
      }
      throw McpException(
        AppErrorCode.mcpUnreachable,
        'The MCP server could not be reached.',
        outcomeUnknown: _toolDispatched,
      );
    } on IOException {
      throw McpException(
        AppErrorCode.mcpUnreachable,
        'The MCP response stream ended unexpectedly.',
        outcomeUnknown: _toolDispatched,
      );
    } on FormatException {
      throw const McpException(
        AppErrorCode.mcpProtocolError,
        'The MCP server sent malformed JSON.',
        reason: 'body_not_json',
      );
    }
  }

  Future<Map<String, dynamic>> _post(
    Map<String, dynamic> request, {
    required int? id,
    required bool notification,
  }) async {
    _checkAdmission();
    if (request['method'] == 'tools/call') _toolDispatched = true;
    final response = await _dio.post<Object?>(
      url.toString(),
      data: request,
      cancelToken: _cancelToken,
      options: Options(
        responseType: ResponseType.stream,
        followRedirects: false,
        validateStatus: (_) => true,
        headers: {
          'Accept': 'application/json, text/event-stream',
          'Content-Type': 'application/json',
          if (bearerToken != null && bearerToken!.isNotEmpty)
            'Authorization': 'Bearer $bearerToken',
          if (_sessionId != null) 'Mcp-Session-Id': _sessionId,
          if (_negotiatedVersion != null)
            'MCP-Protocol-Version': _negotiatedVersion,
        },
      ),
    );
    if (response.statusCode == 401 || response.statusCode == 403) {
      // OAuth authorization flows are outside this bearer-token transport.
      throw const McpException(
        AppErrorCode.mcpAuthFailed,
        'MCP sign-in failed. OAuth servers are not supported yet.',
      );
    }
    final status = response.statusCode ?? 0;
    if (status < 200 || status >= 300) throw _statusFailure(status);
    final session = response.headers.value('mcp-session-id');
    if (session != null && session.isNotEmpty) _sessionId = session;
    if (notification && response.statusCode == 202) return const {};
    final body = response.data;
    if (body is! ResponseBody) {
      throw const McpException(
        AppErrorCode.mcpProtocolError,
        'The MCP server sent an unreadable reply.',
      );
    }
    if (notification) return const {};
    final method = request['method'] as String;
    final contentType = response.headers.value('content-type') ?? '';
    if (contentType.toLowerCase().contains('text/event-stream')) {
      final dataLines = <String>[];
      final lines = const LineSplitter().bind(
        utf8.decoder.bind(_limitedStream(body.stream)),
      );
      await for (final line in lines) {
        if (line.isEmpty) {
          if (dataLines.isEmpty) continue;
          final decoded = jsonDecode(dataLines.join('\n'));
          dataLines.clear();
          if (decoded is Map<String, dynamic>) {
            final matched = _matchedResponse(decoded, id!, method: method);
            if (matched != null) return matched;
          }
        } else if (line.startsWith('data:')) {
          dataLines.add(line.substring(5).trimLeft());
        }
      }
      if (dataLines.isNotEmpty) {
        final decoded = jsonDecode(dataLines.join('\n'));
        if (decoded is Map<String, dynamic>) {
          final matched = _matchedResponse(decoded, id!, method: method);
          if (matched != null) return matched;
        }
      }
    } else {
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in _limitedStream(body.stream)) {
        bytes.add(chunk);
      }
      final text = utf8.decode(bytes.takeBytes());
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) {
        final matched = _matchedResponse(decoded, id!, method: method);
        if (matched != null) return matched;
      }
    }
    throw const McpException(
      AppErrorCode.mcpProtocolError,
      'The MCP server reply did not match the request.',
      reason: 'reply_unmatched',
    );
  }

  /// A server or gateway that is down, overloaded or rate limiting is
  /// unreachable; only a refused request shape is a protocol error.
  static McpException _statusFailure(int status) => switch (status) {
    408 => const McpException(
      AppErrorCode.mcpUnreachable,
      'The MCP server could not be reached.',
      reason: 'http_408',
    ),
    429 => const McpException(
      AppErrorCode.mcpUnreachable,
      'The MCP server could not be reached.',
      reason: 'http_429',
    ),
    >= 500 => const McpException(
      AppErrorCode.mcpUnreachable,
      'The MCP server could not be reached.',
      reason: 'http_5xx',
    ),
    >= 400 => const McpException(
      AppErrorCode.mcpProtocolError,
      'The MCP server rejected the request.',
      reason: 'http_4xx',
    ),
    // Redirects are not followed: the configured URL is not the endpoint.
    >= 300 => const McpException(
      AppErrorCode.mcpProtocolError,
      'The MCP server rejected the request.',
      reason: 'http_3xx',
    ),
    _ => const McpException(
      AppErrorCode.mcpProtocolError,
      'The MCP server rejected the request.',
    ),
  };

  Stream<Uint8List> _limitedStream(Stream<Uint8List> source) async* {
    var size = 0;
    final iterator = StreamIterator(source);
    try {
      while (await Future.any([
        iterator.moveNext(),
        _cancelled.future.then<bool>((_) => throw _cancellationError()),
      ])) {
        final chunk = iterator.current;
        size += chunk.length;
        if (_discovering) {
          _catalogBytes += chunk.length;
          if (_catalogBytes > maxCatalogBytes) {
            const failure = McpException(
              AppErrorCode.mcpProtocolError,
              'The MCP catalogue exceeds its total byte limit.',
            );
            cancel(failure);
            throw failure;
          }
        }
        if (size > maxResponseBytes) {
          throw const McpException(
            AppErrorCode.mcpProtocolError,
            'The MCP server reply is too large.',
          );
        }
        yield chunk;
      }
    } finally {
      await iterator.cancel();
    }
  }

  Map<String, dynamic>? _matchedResponse(
    Map<String, dynamic> message,
    int id, {
    required String method,
  }) {
    // A server-to-client request (ping, roots/list) may reuse our id; only a
    // message without a method can be the response.
    if (message.containsKey('method') || message['id'] != id) return null;
    if (message['jsonrpc'] != '2.0') {
      throw const McpException(
        AppErrorCode.mcpProtocolError,
        'The MCP server sent an invalid JSON-RPC reply.',
      );
    }
    final error = message['error'];
    if (error != null) {
      if (method != 'tools/call') {
        throw const McpException(
          AppErrorCode.mcpProtocolError,
          'The MCP server returned a protocol error.',
          reason: 'jsonrpc_error',
        );
      }
      // The server refused this tool call. A malformed request, unknown
      // tool or invalid arguments are refused before the tool runs; any
      // other error may follow a partial run, so its effect stays unknown.
      final refusedBeforeRun = const {
        -32700,
        -32600,
        -32601,
        -32602,
      }.contains(error is Map ? error['code'] : null);
      throw McpException(
        AppErrorCode.mcpToolError,
        refusedBeforeRun
            ? 'The MCP tool reported an error.'
            : 'The MCP tool reported an error. $_unknownResultHint',
        outcomeUnknown: !refusedBeforeRun,
        reason: 'jsonrpc_error',
      );
    }
    final result = message['result'];
    if (result is Map<String, dynamic>) return result;
    throw const McpException(
      AppErrorCode.mcpProtocolError,
      'The MCP server result was invalid.',
    );
  }

  Future<void> close() async {
    _closed = true;
    cancel();
    _dio.close(force: true);
  }
}
