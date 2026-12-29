// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_response_decoder.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/debug_control/log_ring_buffer.dart';
import 'package:unboundchat/services/debug_control/session_logger.dart';

void main() {
  test('real provider decoding accounts cumulative usage only once', () async {
    final logger = SessionLogger(ringBuffer: LogRingBuffer());
    await logger.start(tokenCap: 20);
    final dir = logger.sessionDir!;
    SessionLogger.registerForStaticHelpers(logger);
    addTearDown(() async {
      SessionLogger.registerForStaticHelpers(null);
      await logger.stop();
      await dir.delete(recursive: true);
    });
    final decoder = OpenRouterResponseDecoder();
    for (final total in [10, 10, 20]) {
      decoder.decode({
        'id': 'generation',
        'choices': [],
        'usage': {
          'prompt_tokens': 5,
          'completion_tokens': total - 5,
          'total_tokens': total,
        },
      });
    }
    expect(logger.tokensUsed, 20);
    expect(logger.tokenCapExceeded, isTrue);
  });

  test('late usage cannot charge the next session', () async {
    final logger = SessionLogger(ringBuffer: LogRingBuffer());
    await logger.start();
    final first = logger.sessionDir!;
    SessionLogger.registerForStaticHelpers(logger);
    final record = SessionLogger.providerUsageRecorder();
    record(
      const TokenUsage(promptTokens: 10, completionTokens: 10, totalTokens: 20),
    );
    await logger.stop();
    await logger.start();
    final second = logger.sessionDir!;
    addTearDown(() async {
      SessionLogger.registerForStaticHelpers(null);
      await logger.stop();
      await first.delete(recursive: true);
      await second.delete(recursive: true);
    });
    record(
      const TokenUsage(promptTokens: 10, completionTokens: 20, totalTokens: 30),
    );
    expect(logger.tokensUsed, 0);
  });
}
