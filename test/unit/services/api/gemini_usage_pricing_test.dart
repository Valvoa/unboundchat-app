// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/direct_model_pricing.dart';

final class _UsageAdapter implements HttpClientAdapter {
  _UsageAdapter(this.metadata, {this.onDispatch, this.prefix = const []});

  final Map<String, Object?> metadata;
  final void Function()? onDispatch;
  final List<Map<String, Object?>> prefix;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    onDispatch?.call();
    final body = {
      'usageMetadata': metadata,
      'candidates': [
        {
          'finishReason': 'STOP',
          'content': {
            'parts': [
              {'text': 'fixture response'},
            ],
          },
        },
      ],
    };
    return ResponseBody(
      Stream.value(
        Uint8List.fromList(
          utf8.encode(
            '${prefix.map((event) => 'data: ${jsonEncode(event)}\n\n').join()}'
            'data: ${jsonEncode(body)}\n\n',
          ),
        ),
      ),
      200,
      headers: {
        Headers.contentTypeHeader: ['text/event-stream'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

Future<TokenUsage> _usage(
  Map<String, Object?> metadata, {
  bool audio = false,
  DateTime Function()? now,
  void Function()? onDispatch,
  List<Map<String, Object?>> prefix = const [],
}) async {
  final service = GeminiService(
    apiKey: 'fixture',
    dio: Dio()
      ..httpClientAdapter = _UsageAdapter(
        metadata,
        onDispatch: onDispatch,
        prefix: prefix,
      ),
    now: now ?? () => DateTime.utc(2026, 10, 1),
    retryPolicy: const GeminiRetryPolicy(maxAttempts: 1),
  );
  final chunks = await service
      .streamMessage(
        modelId: 'gemini-2.5-flash',
        messages: [
          GeminiChatMessage(
            role: 'user',
            content: 'fixture',
            files: audio
                ? const [
                    GeminiFileAttachment(
                      base64Data: 'AQI=',
                      mimeType: 'audio/wav',
                      fileName: 'fixture.wav',
                    ),
                  ]
                : const [],
          ),
        ],
      )
      .toList();
  return chunks.map((chunk) => chunk.usage).whereType<TokenUsage>().last;
}

void main() {
  const counts = <String, Object?>{
    'promptTokenCount': 1000,
    'candidatesTokenCount': 100,
    'thoughtsTokenCount': 20,
    'cachedContentTokenCount': 200,
    'totalTokenCount': 1120,
  };

  test(
    'actual Gemini stream retains thinking, cache and audio tariff counts',
    () async {
      final usage = await _usage({
        ...counts,
        'promptTokensDetails': [
          {'modality': 'AUDIO', 'tokenCount': 400},
          {'modality': 'TEXT', 'tokenCount': 600},
        ],
        'cacheTokensDetails': [
          {'modality': 'AUDIO', 'tokenCount': 100},
          {'modality': 'TEXT', 'tokenCount': 100},
        ],
        'serviceTier': 'STANDARD',
      }, audio: true);
      expect(usage.completionTokens, 120);
      expect(usage.audioPromptTokens, 400);
      expect(usage.audioCachedTokens, 100);
      expect(usage.costEstimateQualified, isTrue);
      expect(
        estimateGoogleDirectCost('gemini-2.5-flash', usage),
        closeTo(.000763, 1e-12),
      );
    },
  );

  test(
    'missing audio/cache breakdown preserves liability as unknown',
    () async {
      final usage = await _usage(counts, audio: true);
      expect(usage.promptTokens, 1000);
      expect(usage.completionTokens, 120);
      expect(usage.audioPromptTokens, isNull);
      expect(usage.audioCachedTokens, isNull);
      expect(estimateGoogleDirectCost('gemini-2.5-flash', usage), isNull);
    },
  );

  for (final entry in <String, Map<String, Object?>>{
    'incomplete counters': {'promptTokenCount': 1000},
    'inconsistent total': {...counts, 'totalTokenCount': 1020},
    'nonstandard service tier': {...counts, 'serviceTier': 'FLEX'},
    'tool-input billing': {...counts, 'toolUsePromptTokenCount': 10},
    'audio output': {
      ...counts,
      'candidatesTokensDetails': [
        {'modality': 'AUDIO', 'tokenCount': 100},
      ],
    },
    'nonconserved modality counts': {
      ...counts,
      'promptTokensDetails': [
        {'modality': 'TEXT', 'tokenCount': 999},
      ],
    },
    'nonconserved text output': {
      ...counts,
      'candidatesTokensDetails': [
        {'modality': 'TEXT', 'tokenCount': 101},
      ],
    },
  }.entries) {
    test('${entry.key} is not fabricated as a complete token bill', () async {
      final usage = await _usage(entry.value);
      expect(usage.costEstimateQualified, isFalse);
      expect(estimateGoogleDirectCost('gemini-2.5-flash', usage), isNull);
    });
  }

  test('earlier grounding charges cannot disappear from final usage', () async {
    final usage = await _usage(
      counts,
      prefix: [
        {
          'candidates': [
            {
              'groundingMetadata': {
                'webSearchQueries': ['fixture'],
              },
              'content': {
                'parts': [
                  {'text': 'prefix'},
                ],
              },
            },
          ],
        },
      ],
    );
    expect(usage.costEstimateQualified, isFalse);
    expect(estimateGoogleDirectCost('gemini-2.5-flash', usage), isNull);
  });

  test(
    'later grounding charges invalidate earlier usage without a usage envelope',
    () async {
      final usage = await _usage(
        counts,
        prefix: [
          {'usageMetadata': counts},
          {
            'candidates': [
              {
                'groundingMetadata': {
                  'webSearchQueries': ['fixture'],
                },
              },
            ],
          },
        ],
      );
      expect(usage.costEstimateQualified, isFalse);
      expect(estimateGoogleDirectCost('gemini-2.5-flash', usage), isNull);
    },
  );

  test(
    'text output breakdown excludes separately charged thinking counts',
    () async {
      final usage = await _usage({
        ...counts,
        'candidatesTokensDetails': [
          {'modality': 'TEXT', 'tokenCount': 100},
        ],
      });
      expect(usage.completionTokens, 120);
      expect(usage.costEstimateQualified, isTrue);
    },
  );

  test('delayed response keeps the original tariff period', () async {
    var clock = DateTime.utc(2026, 12, 31, 23, 59, 59);
    final started = clock;
    final usage = await _usage(
      counts,
      now: () => clock,
      onDispatch: () => clock = DateTime.utc(2027, 1, 1),
    );
    expect(usage.requestStartedAt, started);
    expect(
      estimateGoogleDirectCost('gemini-3.8-flash', usage),
      closeTo(.001065, 1e-12),
    );
    expect(clock, DateTime.utc(2027, 1, 1));
  });
}
