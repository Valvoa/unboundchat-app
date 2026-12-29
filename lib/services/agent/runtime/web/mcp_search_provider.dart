// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math';

import '../../../tools/public_url_fetch_transport.dart';

/// A search provider describes one anonymous request and metadata parser.
abstract interface class NativeSearchProvider {
  String get backend;
  Future<PublicUrlFetchResponse> request(
    PublicUrlFetchTransport transport,
    String query,
    int limit,
    Future<void> cancellationSignal,
  );
  List<Map<String, String>> parse(String body);
}

/// Public MCP tools/call only; no account, cookies, extract API or model calls.
class McpSearchProvider implements NativeSearchProvider {
  McpSearchProvider(this.backend);

  @override
  final String backend;
  late final String _sessionId = List.generate(
    16,
    (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  @override
  Future<PublicUrlFetchResponse> request(
    PublicUrlFetchTransport transport,
    String query,
    int limit,
    Future<void> cancellationSignal,
  ) {
    if (!{'exa_mcp', 'parallel_mcp'}.contains(backend)) {
      throw const FormatException('Unsupported MCP search provider');
    }
    return transport.postJson(
      Uri.parse(
        backend == 'exa_mcp'
            ? 'https://mcp.exa.ai/mcp'
            : 'https://search.parallel.ai/mcp',
      ),
      payload: {
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'tools/call',
        'params': {
          'name': backend == 'exa_mcp' ? 'web_search_exa' : 'web_search',
          'arguments': backend == 'exa_mcp'
              ? {'query': query, 'numResults': limit}
              : {
                  'objective': query,
                  'search_queries': [query],
                  'session_id': _sessionId,
                },
        },
      },
      cancellationSignal: cancellationSignal,
    );
  }

  @override
  List<Map<String, String>> parse(String body) {
    final text = _text(body);
    if (backend == 'parallel_mcp') {
      final data = jsonDecode(text);
      if (data is! Map || data['results'] is! List) {
        throw const FormatException('Expected search results');
      }
      return (data['results'] as List).map((row) {
        if (row is! Map ||
            row['url'] is! String ||
            row['title'] is! String ||
            row['excerpts'] is! List ||
            (row['excerpts'] as List).any((v) => v is! String)) {
          throw const FormatException('Invalid search result');
        }
        return {
          'title': row['title'] as String,
          'url': row['url'] as String,
          'description': (row['excerpts'] as List).join(' '),
        };
      }).toList();
    }
    // Observed successful Exa tools/call no-match response. Only this exact
    // message is empty; unknown text and MCP errors remain typed failures.
    if (text.trim() ==
        'No search results found. Please try a different query.') {
      return const [];
    }
    final rows = <Map<String, String>>[];
    Map<String, String>? row;
    var highlights = false;
    for (final raw in text.split(RegExp(r'\r\n|\r|\n'))) {
      final line = raw.trim();
      if (line.startsWith('Title:')) {
        if (row != null) rows.add(row);
        row = {'title': line.substring(6).trim(), 'url': '', 'description': ''};
        highlights = false;
      } else if (line.startsWith('URL:') && row != null) {
        row['url'] = line.substring(4).trim();
        highlights = false;
      } else if (line.startsWith('Highlights:') && row != null) {
        highlights = true;
        row['description'] = line.substring(11).trim();
      } else if (line == '---' ||
          line.startsWith('Published:') ||
          line.startsWith('Author:')) {
        highlights = false;
      } else if (highlights && row != null && line.isNotEmpty) {
        row['description'] = '${row['description']} $line'.trim();
      }
    }
    if (row != null) rows.add(row);
    if (rows.isEmpty || rows.any((row) => row['url']!.isEmpty)) {
      throw const FormatException('Unrecognized Exa search metadata');
    }
    return rows;
  }

  String _text(String body) {
    final payloads = <String>[];
    if (body.trimLeft().startsWith('{')) {
      payloads.add(body);
    } else {
      final frames = body
          .replaceAll('\r\n', '\n')
          .replaceAll('\r', '\n')
          .split('\n\n');
      for (final frame in frames) {
        final data = frame
            .split('\n')
            .where((l) => l.startsWith('data:'))
            .map((l) => l.substring(5).replaceFirst(RegExp(r'^ '), ''))
            .join('\n');
        if (data.isNotEmpty && data != '[DONE]') payloads.add(data);
      }
    }
    String? resultText;
    for (final payload in payloads) {
      final envelope = jsonDecode(payload);
      if (envelope is! Map || envelope['jsonrpc'] != '2.0') {
        throw const FormatException('Invalid MCP envelope');
      }
      // Notifications carry no response evidence.
      if (!envelope.containsKey('id')) continue;
      if (envelope['id'] != 1) {
        throw const FormatException('MCP response mismatch');
      }
      final result = envelope['result'];
      if (envelope['error'] != null ||
          (result is Map && result['isError'] == true)) {
        final encoded = jsonEncode(envelope).toLowerCase();
        throw McpSearchError(
          RegExp(r'rate.?limit|quota|too many requests|429').hasMatch(encoded)
              ? 'blocked'
              : 'provider_error',
        );
      }
      if (result is! Map || result['content'] is! List || resultText != null) {
        throw const FormatException('Invalid MCP result');
      }
      final texts = <String>[];
      for (final block in result['content'] as List) {
        if (block is Map &&
            block['type'] == 'text' &&
            block['text'] is String) {
          texts.add(block['text'] as String);
        }
      }
      if (texts.isEmpty) throw const FormatException('MCP result has no text');
      resultText = texts.join('\n---\n');
    }
    if (resultText == null) throw const FormatException('No MCP response');
    return resultText;
  }
}

/// Sanitized provider outcome; vendor-controlled error messages stay private.
class McpSearchError implements Exception {
  const McpSearchError(this.status);
  final String status;
}
