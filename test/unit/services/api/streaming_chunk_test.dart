// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';

void main() {
  group('StreamingChunk', () {
    test('hasContent returns true for text content', () {
      const chunk = StreamingChunk(content: 'Hello');
      expect(chunk.hasContent, isTrue);
    });

    test('hasContent returns true for reasoning content', () {
      const chunk = StreamingChunk(reasoning: 'Thinking...');
      expect(chunk.hasContent, isTrue);
    });

    test('hasContent returns true for image URLs', () {
      const chunk = StreamingChunk(imageUrls: ['https://example.com/img.png']);
      expect(chunk.hasContent, isTrue);
    });

    test('hasContent returns false for empty chunk', () {
      const chunk = StreamingChunk();
      expect(chunk.hasContent, isFalse);
    });

    test('hasContent returns false for empty strings', () {
      const chunk = StreamingChunk(content: '', reasoning: '');
      expect(chunk.hasContent, isFalse);
    });

    test('hasReasoning detects reasoning content', () {
      const chunk = StreamingChunk(reasoning: 'Let me think...');
      expect(chunk.hasReasoning, isTrue);
      expect(chunk.hasContent, isTrue);
    });

    test('hasImages detects image URLs', () {
      const withImages = StreamingChunk(
        imageUrls: ['data:image/png;base64,abc123'],
      );
      const withoutImages = StreamingChunk(content: 'text');

      expect(withImages.hasImages, isTrue);
      expect(withoutImages.hasImages, isFalse);
    });

    test('hasUsage detects token usage', () {
      const withUsage = StreamingChunk(
        usage: TokenUsage(
          promptTokens: 10,
          completionTokens: 20,
          totalTokens: 30,
        ),
      );
      const withoutUsage = StreamingChunk(content: 'text');

      expect(withUsage.hasUsage, isTrue);
      expect(withoutUsage.hasUsage, isFalse);
    });

    test('hasGenerationId detects generation ID', () {
      const chunk = StreamingChunk(generationId: 'gen-abc123');
      expect(chunk.hasGenerationId, isTrue);
    });

    test('hasCitations detects web search citations', () {
      const chunk = StreamingChunk(
        citations: [WebSearchCitation(url: 'https://example.com')],
      );
      expect(chunk.hasCitations, isTrue);
    });

    test('hasSearchImages detects search images', () {
      const chunk = StreamingChunk(
        searchImages: [WebSearchImage(url: 'https://example.com/img.jpg')],
      );
      expect(chunk.hasSearchImages, isTrue);
    });

    test('hasToolCalls detects tool calls', () {
      const chunk = StreamingChunk(
        toolCalls: [
          {
            'id': 'call_1',
            'type': 'function',
            'function': {'name': 'get_weather', 'arguments': '{"city": "NYC"}'},
          },
        ],
      );
      expect(chunk.hasToolCalls, isTrue);
    });

    test('isToolCallFinish checks finish reason', () {
      const toolFinish = StreamingChunk(finishReason: 'tool_calls');
      const normalFinish = StreamingChunk(finishReason: 'stop');
      const noFinish = StreamingChunk(content: 'text');

      expect(toolFinish.isToolCallFinish, isTrue);
      expect(normalFinish.isToolCallFinish, isFalse);
      expect(noFinish.isToolCallFinish, isFalse);
    });

    test('webSearchUsed flag is independent of content', () {
      const chunk = StreamingChunk(
        content: 'Search results...',
        webSearchUsed: true,
        citations: [WebSearchCitation(url: 'https://example.com')],
      );

      expect(chunk.webSearchUsed, isTrue);
      expect(chunk.hasCitations, isTrue);
    });
  });

  group('TokenUsage', () {
    test('stores all token counts', () {
      const usage = TokenUsage(
        promptTokens: 150,
        completionTokens: 250,
        totalTokens: 400,
      );

      expect(usage.promptTokens, 150);
      expect(usage.completionTokens, 250);
      expect(usage.totalTokens, 400);
    });

    test('toString formats correctly', () {
      const usage = TokenUsage(
        promptTokens: 10,
        completionTokens: 20,
        totalTokens: 30,
      );

      expect(
        usage.toString(),
        'TokenUsage(prompt: 10, completion: 20, total: 30)',
      );
    });
  });

  group('WebSearchCitation', () {
    test('parses standard citation JSON', () {
      final citation = WebSearchCitation.fromJson({
        'url': 'https://example.com/article',
        'title': 'Example Article',
        'snippet': 'This is a relevant snippet',
        'start_index': 0,
        'end_index': 50,
        'citation_index': 1,
      });

      expect(citation.url, 'https://example.com/article');
      expect(citation.title, 'Example Article');
      expect(citation.snippet, 'This is a relevant snippet');
      expect(citation.startIndex, 0);
      expect(citation.endIndex, 50);
      expect(citation.citationIndex, 1);
    });

    test('parses url_citation nested format', () {
      final citation = WebSearchCitation.fromJson({
        'type': 'url_citation',
        'url_citation': {
          'url': 'https://nested.example.com',
          'title': 'Nested Title',
        },
        'text': 'Annotation text',
        'start_index': 10,
        'end_index': 30,
      });

      expect(citation.url, 'https://nested.example.com');
      expect(citation.title, 'Nested Title');
      expect(citation.snippet, 'Annotation text');
    });

    test('handles missing fields gracefully', () {
      final citation = WebSearchCitation.fromJson({});

      expect(citation.url, '');
      expect(citation.title, isNull);
      expect(citation.snippet, isNull);
      expect(citation.startIndex, isNull);
      expect(citation.endIndex, isNull);
    });

    test('prefers direct url over nested url_citation', () {
      final citation = WebSearchCitation.fromJson({
        'url': 'https://direct.com',
        'url_citation': {'url': 'https://nested.com'},
      });

      // Direct url takes priority in the ?? chain
      expect(citation.url, 'https://direct.com');
    });

    test('falls back to text field for snippet', () {
      final citation = WebSearchCitation.fromJson({
        'url': 'https://example.com',
        'text': 'Text as snippet',
      });

      expect(citation.snippet, 'Text as snippet');
    });
  });

  group('WebSearchImage', () {
    test('parses standard image JSON', () {
      final image = WebSearchImage.fromJson({
        'url': 'https://example.com/image.jpg',
        'thumbnail_url': 'https://example.com/thumb.jpg',
        'title': 'An image',
        'source_url': 'https://example.com/page',
        'source_name': 'Example',
        'width': 800,
        'height': 600,
      });

      expect(image.url, 'https://example.com/image.jpg');
      expect(image.thumbnailUrl, 'https://example.com/thumb.jpg');
      expect(image.title, 'An image');
      expect(image.sourceUrl, 'https://example.com/page');
      expect(image.sourceName, 'Example');
      expect(image.width, 800);
      expect(image.height, 600);
    });

    test('handles alternate field names', () {
      final image = WebSearchImage.fromJson({
        'image_url': 'https://alt.example.com/img.png',
        'thumbnailUrl': 'https://alt.example.com/t.png',
        'alt': 'Alt text as title',
        'sourceUrl': 'https://alt.example.com',
        'sourceName': 'Alt Source',
      });

      expect(image.url, 'https://alt.example.com/img.png');
      expect(image.thumbnailUrl, 'https://alt.example.com/t.png');
      expect(image.title, 'Alt text as title');
      expect(image.sourceUrl, 'https://alt.example.com');
      expect(image.sourceName, 'Alt Source');
    });

    test('handles missing fields gracefully', () {
      final image = WebSearchImage.fromJson({});

      expect(image.url, '');
      expect(image.thumbnailUrl, isNull);
      expect(image.title, isNull);
      expect(image.width, isNull);
      expect(image.height, isNull);
    });
  });

  group('GenerationInfo', () {
    test('parses from JSON', () {
      final info = GenerationInfo.fromJson({
        'id': 'gen-123',
        'upstream_id': 'chatcmpl-abc',
        'total_cost': 0.00025,
        'cache_discount': 0.0001,
        'model': 'openai/gpt-4o',
        'provider_name': 'OpenAI',
        'tokens_prompt': 100,
        'tokens_completion': 50,
        'num_search_results': 3,
        'latency': 1500,
        'generation_time': 1200,
        'finish_reason': 'stop',
        'cancelled': false,
        'created_at': '2025-01-15T10:00:00Z',
      });

      expect(info.id, 'gen-123');
      expect(info.upstreamId, 'chatcmpl-abc');
      expect(info.totalCost, 0.00025);
      expect(info.cacheDiscount, 0.0001);
      expect(info.model, 'openai/gpt-4o');
      expect(info.providerName, 'OpenAI');
      expect(info.promptTokens, 100);
      expect(info.completionTokens, 50);
      expect(info.numSearchResults, 3);
      expect(info.finishReason, 'stop');
      expect(info.cancelled, isFalse);
    });
  });
}
