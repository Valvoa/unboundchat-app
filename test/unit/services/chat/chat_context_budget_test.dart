// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/chat/chat_context_budget.dart';

const smallModel = UnifiedModel(
  id: 'small',
  name: 'Small',
  provider: ApiProviderType.openRouter,
  contextLength: 8000,
);

void main() {
  for (final size in [1024 * 1024, 3 * 1024 * 1024]) {
    test('realistic $size byte image fits ordinary model context', () {
      const model = UnifiedModel(
        id: 'openai/gpt-4o',
        name: 'GPT',
        provider: ApiProviderType.openRouter,
        contextLength: 128000,
      );
      final messages = [
        ChatMessage(
          role: 'user',
          content: 'describe',
          images: [
            ImageAttachment(
              base64Data: 'A' * (((size + 2) ~/ 3) * 4),
              mimeType: 'image/png',
            ),
          ],
        ),
      ];
      expect(
        applyChatContextTokenBudget(
          messages,
          budgetTokens: chatContextTokenBudget(model),
          model: model,
        ).fits,
        isTrue,
      );
    });
  }

  test(
    'image estimates follow provider families rather than encoded length',
    () {
      const message = ChatMessage(
        role: 'user',
        content: '',
        images: [ImageAttachment(base64Data: 'AAAA', mimeType: 'image/png')],
      );
      for (final entry in [
        (ApiProviderType.google, 'gemini', 8192),
        (ApiProviderType.openAi, 'gpt-4o', 4096),
        (ApiProviderType.openRouter, 'anthropic/claude-sonnet-4', 4096),
        (ApiProviderType.selfHosted, 'gpt-4o', 16384),
      ]) {
        final model = UnifiedModel(
          id: entry.$2,
          name: 'Vision',
          provider: entry.$1,
        );
        expect(chatContextEstimateTokens(message, model: model), entry.$3);
      }
    },
  );

  test('attachment byte ceiling is independent of a huge context window', () {
    final message = ChatMessage(
      role: 'user',
      content: '',
      images: [
        ImageAttachment(
          base64Data: 'A' * (chatContextMaxEncodedAttachmentBytes + 4),
          mimeType: 'image/png',
        ),
      ],
    );
    expect(
      applyChatContextTokenBudget([message], budgetTokens: 100000000).fits,
      isFalse,
    );
  });

  test('huge turns trim by tokens despite a count below twenty', () {
    final messages = [
      for (var i = 0; i < 3; i++) ...[
        ChatMessage(role: 'user', content: 'x' * 200000),
        const ChatMessage(role: 'assistant', content: 'ok'),
      ],
    ];
    final outcome = applyChatContextTokenBudget(
      messages,
      budgetTokens: chatContextTokenBudget(smallModel),
    );
    expect(chatContextTokenBudget(smallModel), 6000);
    expect(outcome.messages, messages.sublist(4));
    expect(outcome.messages.first, same(messages[4]));
    expect(outcome.droppedMessages, 4);
    expect(outcome.estimatedTokensFreed, 100002);
    expect(messages, hasLength(6));
  });

  test('under budget keeps the same list and message instances', () {
    final messages = [
      const ChatMessage(role: 'user', content: 'Hi'),
      const ChatMessage(role: 'assistant', content: 'Hello'),
      const ChatMessage(role: 'user', content: 'More'),
    ];
    final outcome = applyChatContextTokenBudget(messages, budgetTokens: 100);
    expect(outcome.messages, same(messages));
    for (var i = 0; i < messages.length; i++) {
      expect(outcome.messages[i], same(messages[i]));
    }
    expect(outcome.droppedMessages, 0);
    expect(outcome.estimatedTokensFreed, 0);
  });

  test('drops a whole tool exchange including both results', () {
    final messages = [
      ChatMessage(role: 'user', content: 'x' * 400),
      const ChatMessage(
        role: 'assistant',
        content: '',
        toolCalls: [
          {'id': 'a'},
          {'id': 'b'},
        ],
      ),
      const ChatMessage(role: 'tool', content: 'one', toolCallId: 'a'),
      const ChatMessage(role: 'tool', content: 'two', toolCallId: 'b'),
      const ChatMessage(role: 'assistant', content: 'Done'),
      const ChatMessage(role: 'user', content: 'Latest'),
    ];
    final outcome = applyChatContextTokenBudget(messages, budgetTokens: 10);
    expect(outcome.messages, [messages.last]);
    expect(outcome.droppedMessages, 5);
  });

  test('reports when the final turn and system messages cannot fit', () {
    final messages = [
      const ChatMessage(role: 'system', content: 'Rules'),
      const ChatMessage(role: 'user', content: 'Old'),
      const ChatMessage(role: 'system', content: 'More rules'),
      const ChatMessage(role: 'assistant', content: 'Old reply'),
      ChatMessage(role: 'user', content: 'x' * 200000),
    ];
    final outcome = applyChatContextTokenBudget(messages, budgetTokens: 1);
    expect(outcome.messages, [messages[0], messages[2], messages.last]);
    expect(outcome.droppedMessages, 2);
    expect(outcome.fits, isFalse);
  });

  test('large final file cannot pass as a small text request', () {
    final outcome = applyChatContextTokenBudget([
      ChatMessage(
        role: 'user',
        content: 'Read this',
        files: [
          FileAttachment(
            base64Data: 'A' * 32000,
            mimeType: 'application/pdf',
            fileName: 'large.pdf',
          ),
        ],
      ),
    ], budgetTokens: 6000);
    expect(outcome.fits, isFalse);
  });

  test('system prompt and tool schemas use the same request budget', () {
    final messages = [
      ChatMessage(role: 'system', content: 's' * 12000),
      const ChatMessage(role: 'user', content: 'Hello'),
    ];
    final outcome = applyChatContextTokenBudget(
      messages,
      budgetTokens: 6000,
      tools: [
        {'description': 't' * 12000},
      ],
    );
    expect(outcome.fits, isFalse);
  });

  test('images and base64 files each make tiny-text turns expensive', () {
    final messages = [
      ChatMessage(
        role: 'user',
        content: 'a',
        images: List.filled(
          16,
          const ImageAttachment(base64Data: 'AAAA', mimeType: 'image/png'),
        ),
      ),
      ChatMessage(
        role: 'user',
        content: 'b',
        files: [
          FileAttachment(
            base64Data: 'A' * 32000,
            mimeType: 'application/pdf',
            fileName: 'test.pdf',
          ),
        ],
      ),
      const ChatMessage(role: 'user', content: 'Latest'),
    ];
    expect(chatContextEstimateTokens(messages[0]), 8193);
    expect(chatContextEstimateTokens(messages[1]), 8001);
    final outcome = applyChatContextTokenBudget(messages, budgetTokens: 8000);
    expect(outcome.messages, [messages.last]);
    expect(outcome.droppedMessages, 2);
    expect(outcome.estimatedTokensFreed, 16194);
  });

  test('unknown context length uses a finite conservative fallback', () {
    const model = UnifiedModel(
      id: 'unknown',
      name: 'Unknown',
      provider: ApiProviderType.openRouter,
    );
    expect(chatContextTokenBudget(model), 96000);
    final messages = [
      ChatMessage(role: 'user', content: 'x' * 400000),
      const ChatMessage(role: 'user', content: 'Latest'),
    ];
    final outcome = applyChatContextTokenBudget(
      messages,
      budgetTokens: chatContextTokenBudget(model),
    );
    expect(outcome.messages, [messages.last]);
  });

  test('serialized tool calls and rounded text count', () {
    expect(
      chatContextEstimateTokens(
        const ChatMessage(
          role: 'assistant',
          content: 'hello',
          toolCalls: [
            {'id': 'a'},
          ],
        ),
      ),
      5,
    );
  });

  test('after trimming removes leading orphan tool messages', () {
    final messages = [
      const ChatMessage(role: 'tool', content: 'orphan'),
      const ChatMessage(
        role: 'assistant',
        content: '',
        toolCalls: [
          {'id': 'a'},
        ],
      ),
      ChatMessage(role: 'user', content: 'x' * 400),
      const ChatMessage(role: 'user', content: 'Latest'),
    ];
    final outcome = applyChatContextTokenBudget(messages, budgetTokens: 10);
    expect(outcome.messages, [messages.last]);
    expect(outcome.droppedMessages, 3);
    expect(outcome.estimatedTokensFreed, 105);
  });

  test('empty and userless inputs are preserved', () {
    final empty = <ChatMessage>[];
    expect(
      applyChatContextTokenBudget(empty, budgetTokens: 0).messages,
      same(empty),
    );
    final messages = [const ChatMessage(role: 'assistant', content: 'Hello')];
    expect(
      applyChatContextTokenBudget(messages, budgetTokens: 0).messages,
      same(messages),
    );
  });
}
