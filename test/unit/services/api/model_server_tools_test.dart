// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/model_server_tools.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_request_builder.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_response_decoder.dart';
import 'package:unboundchat/services/api/openrouter/sse_parser.dart';

void main() {
  test(
    'OpenRouter keeps function tools and adds server tools only on request',
    () {
      final base = buildStreamRequest(
        modelId: 'openai/gpt-test',
        messages: const [ChatMessage(role: 'user', content: 'Hi')],
      );
      expect(base, isNot(contains('tools')));
      final request = buildStreamRequest(
        modelId: 'openai/gpt-test',
        messages: const [ChatMessage(role: 'user', content: 'Hi')],
        tools: const [
          {
            'type': 'function',
            'function': {'name': 'lookup'},
          },
        ],
        serverTools: const [
          ModelServerTool.webSearch(
            maxResults: 3,
            maxTotalResults: 8,
            searchContextSize: 'high',
            allowedDomains: ['example.org'],
            excludedDomains: ['spam.example'],
          ),
          ModelServerTool.webFetch(engine: 'exa', maxContentTokens: 5000),
        ],
      );
      expect(request['tools'], [
        {
          'type': 'function',
          'function': {'name': 'lookup'},
        },
        {
          'type': 'openrouter:web_search',
          'parameters': {
            'engine': 'auto',
            'max_results': 3,
            'max_total_results': 8,
            'search_context_size': 'high',
            'allowed_domains': ['example.org'],
            'excluded_domains': ['spam.example'],
          },
        },
        {
          'type': 'openrouter:web_fetch',
          'parameters': {'engine': 'exa', 'max_content_tokens': 5000},
        },
      ]);
    },
  );

  test(
    'OpenRouter SSE keeps citations on final chunk and reports search',
    () async {
      final file = File(
        'test/fixtures/web_extract/openrouter_stream_valid.sse',
      );
      final decoder = OpenRouterResponseDecoder(
        serverToolsEnabled: true,
        onServerToolActivity: (activity) => activities.add(activity),
      );
      final chunks = <dynamic>[];
      await for (final event in parseSseEvents(
        Stream.value(utf8.encode(await file.readAsString())),
      )) {
        final chunk = decoder.decode(event);
        if (chunk != null) chunks.add(chunk);
      }
      expect(chunks.last.citations.single.url, 'https://example.org/a');
      expect(chunks.last.citations.single.startIndex, 0);
      expect(chunks.last.webSearchUsed, true);
      expect(activities.single.count, 1);
      expect(activities.single.queries, ['latest news']);
    },
  );

  test('malformed OpenRouter choices refuse answer publication', () {
    expect(
      () => OpenRouterResponseDecoder().decode({'choices': 'unexpected'}),
      throwsFormatException,
    );
  });

  test(
    'malformed recorded SSE fixture refuses later search and terminal events',
    () async {
      final bytes = await File(
        'test/fixtures/web_extract/openrouter_stream.sse',
      ).readAsBytes();
      final decoded = <Map<String, dynamic>>[];
      final parser = parseSseEvents(Stream.value(bytes)).map((event) {
        decoded.add(event);
        return event;
      });
      await expectLater(
        parser.toList(),
        throwsA(
          isA<OpenRouterException>().having(
            (error) => error.code,
            'code',
            ApiErrorCode.apiError,
          ),
        ),
      );
      expect(decoded, hasLength(1));
      expect(decoded.single['choices'], isA<List>());
    },
  );

  test('legacy web plugin does not repeat citations on the final chunk', () {
    final decoder = OpenRouterResponseDecoder(webSearchEnabled: true);
    final first = decoder.decode({
      'choices': [
        {
          'delta': {
            'annotations': [
              {'type': 'url_citation', 'url': 'https://example.org/old'},
            ],
          },
        },
      ],
    });
    final last = decoder.decode({
      'choices': [
        {'finish_reason': 'stop'},
      ],
    });
    expect(first!.citations, hasLength(1));
    expect(last!.citations, isNull);
  });
}

final activities = <ModelServerToolActivity>[];
