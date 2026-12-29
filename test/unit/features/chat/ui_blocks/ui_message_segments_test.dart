// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_block.dart';
import 'package:unboundchat/features/chat/domain/ui_blocks/ui_message_segments.dart';

const payload = '{"type":"stats","items":[{"label":"A","value":"2"}]}';
void main() {
  test('plain text and empty text remain one verbatim segment', () {
    for (final text in [
      '',
      'hello\n\nworld',
      'an inline ```ui example',
      'UI ui',
    ]) {
      final result = splitUiSegments(text);
      expect(result, hasLength(1));
      expect((result.single as UiMarkdownSegment).markdown, text);
    }
  });
  test('block in middle preserves blank lines and raw source', () {
    final result = splitUiSegments('before\n\n```ui\n$payload\n```\n\nafter');
    expect(result, hasLength(3));
    expect((result[0] as UiMarkdownSegment).markdown, 'before\n\n');
    expect((result[1] as UiBlockSegment).block, isA<UiStatsBlock>());
    expect((result[1] as UiBlockSegment).source, '$payload\n');
    expect((result[2] as UiMarkdownSegment).markdown, '\n\nafter');
  });
  test('two blocks retain their order', () {
    final result = splitUiSegments(
      '```ui\n$payload\n```\n~~~ui\n$payload\n~~~',
    );
    expect(result, hasLength(3));
    expect(result[0], isA<UiBlockSegment>());
    expect((result[1] as UiMarkdownSegment).markdown, '\n');
    expect(result[2], isA<UiBlockSegment>());
  });
  test('unterminated tail becomes pending, including an empty body', () {
    for (final tail in [
      '```ui',
      '```ui\n',
      '```ui\n{"type":',
      '~~~ui\n$payload',
    ]) {
      final result = splitUiSegments('before\n$tail', isStreaming: true);
      expect(result, hasLength(2));
      expect((result.first as UiMarkdownSegment).markdown, 'before\n');
      expect(result.last, isA<UiPendingBlockSegment>());
    }
  });
  test('nested ui fence inside ordinary markdown fence stays markdown', () {
    const text = '```markdown\n```ui\n$payload\n```\n```';
    final result = splitUiSegments(text);
    expect(result, hasLength(1));
    expect((result.single as UiMarkdownSegment).markdown, text);
  });
  test(
    'ordinary long fences shield shorter fences and opposite fence chars',
    () {
      const text = '````markdown\n```ui\n$payload\n```\n~~~ui\n{}\n~~~\n````';
      final result = splitUiSegments(text);
      expect((result.single as UiMarkdownSegment).markdown, text);
      expect(
        splitUiSegments('$text\n```ui\n$payload\n```').last,
        isA<UiBlockSegment>(),
      );
    },
  );
  test('tilde fences and whitespace trimmed case-insensitive ui work', () {
    for (final opening in [
      '~~~ui',
      '```UI',
      '```\u00a0UI\u00a0',
      '``` ui \t',
      '  ~~~~ Ui ',
    ]) {
      final closer = opening.contains('~') ? '~~~~~' : '````';
      expect(
        (splitUiSegments('$opening\n$payload\n$closer').single
                as UiBlockSegment)
            .block,
        isA<UiStatsBlock>(),
      );
    }
  });
  test('ui followed by other words is an ordinary fence', () {
    const text = '```ui extra\n$payload\n```';
    expect((splitUiSegments(text).single as UiMarkdownSegment).markdown, text);
    const nested = '```ui extra\n```ui\n$payload\n```';
    expect(
      (splitUiSegments(nested).single as UiMarkdownSegment).markdown,
      nested,
    );
  });
  test('closing fence must match character and reach opening length', () {
    for (final close in ['```', '~~~~', '```` words']) {
      expect(
        splitUiSegments('````ui\n$payload\n$close', isStreaming: true).single,
        isA<UiPendingBlockSegment>(),
      );
    }
    final result = splitUiSegments('````ui\n$payload\n```\n`````');
    expect(result.single, isA<UiBlockSegment>());
    expect((result.single as UiBlockSegment).block, isA<UiBlockInvalid>());
  });
  test('CRLF line endings are preserved exactly', () {
    final result = splitUiSegments(
      'before\r\n\r\n```ui\r\n$payload\r\n```\r\n\r\nafter',
    );
    expect((result[0] as UiMarkdownSegment).markdown, 'before\r\n\r\n');
    expect((result[1] as UiBlockSegment).source, '$payload\r\n');
    expect((result[2] as UiMarkdownSegment).markdown, '\r\n\r\nafter');
  });
  test('invalid JSON remains a closed block with raw source', () {
    final result =
        splitUiSegments('```ui\n{broken\n```').single as UiBlockSegment;
    expect(result.source, '{broken\n');
    expect((result.block as UiBlockInvalid).source, result.source);
    expect(
      (result.block as UiBlockInvalid).reason,
      UiBlockInvalidReason.malformedJson,
    );
  });
  test('a completed block followed by a pending block keeps both', () {
    final result = splitUiSegments(
      '```ui\n$payload\n```\n\n```ui\n{',
      isStreaming: true,
    );
    expect(result.map((s) => s.runtimeType), [
      UiBlockSegment,
      UiMarkdownSegment,
      UiPendingBlockSegment,
    ]);
    expect((result[1] as UiMarkdownSegment).markdown, '\n\n');
  });
  test('20 KB messages split in less than 20 ms', () {
    final prose = 'A plain line of text.\n' * 950;
    final text = '$prose```ui\n$payload\n```\n';
    // Warm the JIT before measuring the streaming rebuild path.
    for (var i = 0; i < 10; i++) {
      splitUiSegments(text);
    }
    final timer = Stopwatch()..start();
    final result = splitUiSegments(text);
    timer.stop();
    expect(text.length, greaterThan(19000));
    expect(result.whereType<UiBlockSegment>(), hasLength(1));
    expect(timer.elapsedMicroseconds, lessThan(20000));
  });
  test('terminal unfinished fences retain exact source after valid blocks', () {
    for (final tail in [
      '```ui',
      '```ui\n',
      '```ui\n{"type":',
      '  ~~~~ ReCiPe \r\n {"title":',
      '````ui\n$payload\n```',
    ]) {
      final result = splitUiSegments('```ui\n$payload\n```\r\n$tail');
      expect(result.first, isA<UiBlockSegment>());
      expect((result[1] as UiMarkdownSegment).markdown, '\r\n');
      expect((result.last as UiIncompleteBlockSegment).source, tail);
      expect(result.whereType<UiPendingBlockSegment>(), isEmpty);
    }
  });
}
