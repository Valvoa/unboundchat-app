// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/chat/streaming/repetition_guard.dart';

void main() {
  const guard = RepetitionGuard();

  // Helper: a realistic degenerate emoticon/emoji loop like the one that
  // triggered this feature (Gemini 3.5 Flash repeating ":) ^_^ <3 😊").
  String emojiSpam(int repeats) {
    const unit = ':) :) :) ^_^ :-) 😊 <3 ';
    return unit * repeats;
  }

  group('trips on runaway repetition', () {
    test('long emoticon/emoji loop is detected and trimmed', () {
      final content =
          'Here is a helpful answer about your task, with a few real '
          'sentences of genuine content that explain what you can do.\n\n'
          '${emojiSpam(400)}';

      final result = guard.analyze(content);

      expect(result, isNotNull);
      // The kept prefix retains the opening of the genuine answer; the trimmed
      // tail is the loop (no emoticons survive in the kept text).
      final kept = content.substring(0, result!.cutIndex);
      expect(kept, contains('helpful answer about your task'));
      expect(kept, isNot(contains('^_^')));
      expect(kept, isNot(contains('😊')));
      expect(result.trimmedChars, greaterThan(800));
    });

    test('entirely degenerate content trims to near the start', () {
      final content = emojiSpam(500);
      final result = guard.analyze(content);
      expect(result, isNotNull);
      expect(result!.cutIndex, lessThan(50));
    });

    test('a single short token repeated thousands of times is caught', () {
      final content = 'ok ' * 2000; // 6000 chars, one distinct token
      final result = guard.analyze(content);
      expect(result, isNotNull);
    });
  });

  group('does NOT trip on legitimate content', () {
    test('short messages are never trimmed', () {
      expect(guard.analyze('Hi there!'), isNull);
      expect(guard.analyze(emojiSpam(5)), isNull); // below the length floor
    });

    test('long, varied prose is left intact', () {
      final buffer = StringBuffer();
      for (var i = 0; i < 120; i++) {
        buffer.writeln(
          'Paragraph $i discusses a distinct idea number $i, weaving in '
          'specific vocabulary, examples, and reasoning unique to topic $i.',
        );
      }
      expect(buffer.length, greaterThan(2000));
      expect(guard.analyze(buffer.toString()), isNull);
    });

    test('a realistic markdown table is not trimmed', () {
      final buffer = StringBuffer('| Name | Role | Location | Notes |\n');
      buffer.writeln('| --- | --- | --- | --- |');
      for (var i = 0; i < 80; i++) {
        buffer.writeln(
          '| Person$i | Engineer level $i | City number $i | Remark $i here |',
        );
      }
      expect(buffer.length, greaterThan(2000));
      expect(guard.analyze(buffer.toString()), isNull);
    });

    test('code with repeated but multi-character lines is not trimmed', () {
      final buffer = StringBuffer();
      for (var i = 0; i < 200; i++) {
        // Tokens like `printf("value");` exceed the average-token-length
        // guard, so repeated code lines are not mistaken for a loop.
        buffer.writeln('    printf("value_$i");');
      }
      expect(buffer.length, greaterThan(2000));
      expect(guard.analyze(buffer.toString()), isNull);
    });

    test('a long bulleted list with varied items is not trimmed', () {
      final buffer = StringBuffer('Here are the steps:\n\n');
      for (var i = 0; i < 100; i++) {
        buffer.writeln('- Step $i: do the specific thing labelled number $i.');
      }
      expect(buffer.length, greaterThan(2000));
      expect(guard.analyze(buffer.toString()), isNull);
    });
  });

  group('cutoff boundary', () {
    test('kept prefix is the genuine answer, cut lands near the runaway', () {
      const clean =
          'A complete, legitimate answer that is long enough on its own to '
          'clear the length floor. It contains many different words so its '
          'token diversity stays high throughout this whole opening section, '
          'which must be preserved by the guard without meaningful loss. '
          'We keep writing distinct sentences here to be safe and thorough. ';
      final content = clean + emojiSpam(400);

      final result = guard.analyze(content);
      expect(result, isNotNull);

      final kept = content.substring(0, result!.cutIndex);
      // The kept text is a prefix of the genuine answer (never corrupted with
      // runaway content)...
      expect(clean.startsWith(kept), isTrue);
      // ...it retains the overwhelming majority of that answer (the boundary
      // is only fuzzy by roughly one window of tokens)...
      expect(kept.length, greaterThan(clean.length - 80));
      // ...and the runaway itself contains no genuine sentences.
      expect(content.substring(result.cutIndex), isNot(contains('legitimate')));
    });
  });
}
