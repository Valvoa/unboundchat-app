// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/chat/presentation/widgets/lightweight_markdown.dart';

import '../../test/store_screenshots/fonts.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadStoreFonts);

  testWidgets('selectable assistant history receives script fallbacks', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.buildDark(),
        home: const Scaffold(
          body: LightweightMarkdown(
            content: '静かな路地とタイルの家を眺めながらコーヒーを一杯。',
            style: AppTypography.chatBody,
          ),
        ),
      ),
    );
    await applyStoreFontFallbacks(tester);
    final editable = tester.state<EditableTextState>(find.byType(EditableText));
    void check(InlineSpan span) {
      if (span is! TextSpan) return;
      expect(span.style?.fontFamilyFallback, containsAll(storeFontFallbacks));
      for (final child in span.children ?? <InlineSpan>[]) {
        check(child);
      }
    }

    check(editable.renderEditable.text!);
  });

  testWidgets(
    'explicit styles receive fallback without replacing primary faces',
    (tester) async {
      const text = 'نسخ שיתוף コピー 分享';
      await tester.pumpWidget(
        const MaterialApp(
          home: Text.rich(
            TextSpan(
              text: text,
              style: AppTypography.controlValue,
              children: [
                TextSpan(text: text, style: AppTypography.displaySerif),
                TextSpan(text: 'Connected'),
                TextSpan(
                  text: 'Connected',
                  style: TextStyle(color: Colors.teal),
                ),
              ],
            ),
          ),
        ),
      );
      await applyStoreFontFallbacks(tester);
      final paragraph = tester.renderObject<RenderParagraph>(
        find.textContaining(text).last,
      );
      final root = paragraph.text as TextSpan;
      final span = root.children!.first as TextSpan;
      expect(span.style!.fontFamily, 'Inter');
      expect(span.style!.fontFamilyFallback, containsAll(storeFontFallbacks));
      final serif = span.children!.first as TextSpan;
      expect(serif.style!.fontFamily, 'InstrumentSerif');
      expect(serif.style!.fontFamilyFallback, containsAll(storeFontFallbacks));
      for (final inherited in span.children!.skip(1).cast<TextSpan>()) {
        expect(inherited.style!.fontFamily, 'Inter');
        expect(
          inherited.style!.fontFamilyFallback,
          containsAll(storeFontFallbacks),
        );
      }
    },
  );

  test('tofu detector rejects a known missing scalar', () async {
    await expectLater(
      verifyStoreGlyphs('negative-control', String.fromCharCode(0x10ffff)),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'diagnostic',
          contains('store_glyph_missing'),
        ),
      ),
    );
  });

  for (final entry in {
    'ru': 'Скопировать Поделиться',
    'ar': 'نسخ مشاركة',
    'he': 'העתק שיתוף',
    'fa': 'کپی اشتراکگذاری',
    'ja': 'コピー 共有 日本語',
    'zh': '复制 分享 中文',
    'ko': '복사 공유 한국어',
    'hi': 'कॉपी साझा करें',
    'th': 'คัดลอก แชร์',
  }.entries) {
    test('explicit product families render ${entry.key} glyphs', () async {
      await verifyStoreGlyphs(entry.key, entry.value);
    });
  }
}
