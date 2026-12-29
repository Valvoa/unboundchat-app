// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/marker_emoji.dart';

void main() {
  test('T7 arrows and every hand skin tone consume the whole marker', () {
    final glyphs = [
      '➡',
      '➡️',
      '👉',
      '👉️',
      for (var tone = 0x1f3fb; tone <= 0x1f3ff; tone++) ...[
        '👉${String.fromCharCode(tone)}',
        '👉${String.fromCharCode(tone)}️',
        '👉️${String.fromCharCode(tone)}',
      ],
    ];
    for (final glyph in glyphs) {
      expect(markerEmojiMatches('$glyph Next'), [
        (start: 0, end: glyph.length, emoji: glyph),
      ]);
    }
    expect(markerEmojiMatches('👉‍💻 Joined\n➡︎ Text arrow'), isEmpty);
  });

  test('markers start lines, headings, lists, cells and kicker segments', () {
    expect(
      markerEmojiMatches(
        '🚨 News\n\n⚠️ Care\n## ✅ Done\n- 📅 Tue\n1. 📍 Here\n| 💡 Tip | 🔒 Safe |\nNews · 🔔 Ping',
      ).map((m) => m.emoji),
      ['🚨', '⚠️', '✅', '📅', '📍', '💡', '🔒', '🔔'],
    );
  });
  test('sentence emoji, unknown emoji and flags stay text', () {
    expect(
      markerEmojiMatches('Hot 🔥 today\n😂 Face\n🇪🇺 Europe\n🦊 Fox\n🍕 Food'),
      isEmpty,
    );
  });
  test('users and code keep their emoji', () {
    expect(markerEmojiMatches('✅ Done', enabled: false), isEmpty);
    expect(
      markerEmojiMatches(
        '`✅ code`\n```text\n⚠️ code\n```\n💡 Tip',
      ).map((m) => m.emoji),
      ['💡'],
    );
  });
  test('VS16 is consumed, VS15 and joined or keycap sequences stay whole', () {
    expect(
      markerEmojiMatches('✔️ Done\n✔ Done\n‼️ Alert').map((m) => m.emoji),
      ['✔️', '✔', '‼️'],
    );
    expect(markerEmojiMatches('1️⃣ One\n☀︎ Text sun\n☀️‍🔥 Joined'), isEmpty);
  });
  test('a literal pipe in a sentence is not a table cell', () {
    expect(markerEmojiMatches('Choose A | ✅ Done'), isEmpty);
  });
}
