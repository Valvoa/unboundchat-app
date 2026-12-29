// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:unboundchat/services/document/agent_document_service.dart';
import 'package:unboundchat/services/document/pdf_document_fonts.dart';

import '../../../helpers/service_failure_logs.dart';

const samples = {
  'Cyrillic': 'Привет мир Україна',
  'Arabic': 'مرحبا بالعالم',
  'Hebrew': 'שלום עולם',
  'Devanagari': 'नमस्ते दुनिया',
  'Thai': 'สวัสดีชาวโลก',
  'Chinese': '你好世界',
  'Korean': '안녕하세요 세계',
  'Japanese kana': 'こんにちは カタカナ',
};

class _Bundle extends CachingAssetBundle {
  _Bundle({this.fail = false});

  final bool fail;
  final loads = <String>[];

  @override
  Future<ByteData> load(String key) async {
    loads.add(key);
    if (fail) throw StateError('private-canary');
    return rootBundle.load(key);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final sample in samples.entries) {
    test('${sample.key}: every code point has a nonzero cmap glyph', () async {
      final theme = await PdfDocumentFonts.bundled.loadTheme();
      final style = theme.defaultTextStyle;
      final parsers = [
        style.fontNormal!,
        ...style.fontFallback,
      ].cast<pw.TtfFont>().map((font) => TtfParser(font.data)).toList();
      for (final rune in sample.value.runes) {
        expect(
          parsers.any((font) => (font.charToGlyphIndexMap[rune] ?? 0) > 0),
          isTrue,
          reason: '${sample.key}: U+${rune.toRadixString(16)}',
        );
      }
      expect((style.fontNormal! as pw.TtfFont).fontName, contains('Inter'));
      expect((style.fontBold! as pw.TtfFont).fontName, contains('Inter'));
      expect(style.fontFallback, hasLength(6));
    });
  }

  const baseNames = {
    'Cyrillic': 'Inter',
    'Arabic': 'NotoSansArabic',
    'Hebrew': 'NotoSansHebrew',
    'Devanagari': 'NotoSansDevanagari',
    'Thai': 'NotoSansThai',
    'Chinese': 'NotoSansSC',
    'Korean': 'NotoSansKR',
    'Japanese kana': 'NotoSansSC',
    'Latin': 'Inter',
  };
  for (final sample in {...samples, 'Latin': 'Hello world'}.entries) {
    test('${sample.key}: dominant script is the paragraph base', () async {
      final theme = await PdfDocumentFonts.bundled.loadTheme();
      final style = PdfDocumentFonts.paragraphStyle(theme, sample.value);
      expect(
        (style.fontNormal! as pw.TtfFont).fontName,
        contains(baseNames[sample.key]),
      );
      expect(style.fontFallback, hasLength(6));
    });
  }

  for (final text in ['Hello world مرحبا', 'مرحبا بالعالم hi']) {
    test('mixed paragraph retains glyph coverage: $text', () async {
      final theme = await PdfDocumentFonts.bundled.loadTheme();
      final style = PdfDocumentFonts.paragraphStyle(theme, text);
      final parsers = [
        style.fontNormal!,
        ...style.fontFallback,
      ].cast<pw.TtfFont>().map((font) => TtfParser(font.data));
      for (final rune in text.runes) {
        expect(
          parsers.any((font) => (font.charToGlyphIndexMap[rune] ?? 0) > 0),
          isTrue,
          reason: 'U+${rune.toRadixString(16)}',
        );
      }
      final document = await const AgentDocumentService().buildPdf(
        fileName: 'mixed',
        content: text,
      );
      expect(document.bytes, isNotEmpty);
    });
  }

  test('emit script samples for renderer inspection', () async {
    final document = await const AgentDocumentService().buildPdf(
      fileName: 'scripts',
      content:
          'Arabic\nمرحبا\nDevanagari\nकि नमस्ते दुनिया\nThai\nสวัสดีชาวโลก',
    );
    final directory = await Directory(
      'build/pdf-font-evidence',
    ).create(recursive: true);
    await File('${directory.path}/scripts.pdf').writeAsBytes(document.bytes);
  });

  test('Arabic paragraph emits connected forms in the PDF', () async {
    final document = await const AgentDocumentService().buildPdf(
      fileName: 'arabic-shaping',
      content: 'مرحبا',
    );
    final streams = _pdfStreams(document.bytes);
    for (final form in ['FEE3', 'FEAE', 'FEA3', 'FE92', 'FE8E']) {
      expect(streams, contains('> <$form>'), reason: 'connected form $form');
    }
  });

  test('first strong character determines paragraph direction', () {
    for (final text in [
      'مرحبا hello',
      'שלום hello',
      '123 (שלום)',
      '... مرحبا',
    ]) {
      expect(pdfParagraphDirection(text), pw.TextDirection.rtl);
    }
    for (final text in ['hello שלום', '123 hello مرحبا', '你好 שלום', '123 !']) {
      expect(pdfParagraphDirection(text), pw.TextDirection.ltr);
    }
  });

  test(
    'mixed scripts embed TrueType fonts and load bundled assets once',
    () async {
      final bundle = _Bundle();
      final fonts = PdfDocumentFonts(bundle: bundle);
      final service = AgentDocumentService(pdfFonts: fonts);
      expect(bundle.loads, isEmpty);
      await service.buildDocx(fileName: 'other', content: 'Other format');
      expect(bundle.loads, isEmpty);
      final documents = await HttpOverrides.runZoned(
        () => Future.wait([
          for (var i = 0; i < 2; i++)
            service.buildPdf(
              fileName: 'mixed',
              content: samples.values.join('\n'),
            ),
        ]),
        createHttpClient: (_) => throw StateError('Network is forbidden'),
      );
      expect(bundle.loads, unorderedEquals(PdfDocumentFonts.assetPaths));
      for (final document in documents) {
        expect(document.bytes.length, greaterThan(1000));
        final pdf = latin1.decode(document.bytes);
        expect(pdf, startsWith('%PDF-'));
        expect(
          RegExp(r'/FontFile2\b').allMatches(pdf).length,
          greaterThanOrEqualTo(7),
        );
        expect(pdf, isNot(contains('/BaseFont/Helvetica')));
      }
    },
  );

  test('asset failure produces a named logged failure and no PDF', () async {
    final logs = captureServiceFailureLogs();
    final bundle = _Bundle(fail: true);
    final service = AgentDocumentService(
      pdfFonts: PdfDocumentFonts(bundle: bundle),
    );
    AgentGeneratedDocument? result;
    await expectLater(
      () async =>
          result = await service.buildPdf(fileName: 'failed', content: 'שלום'),
      throwsA(isA<PdfFontAssetLoadException>()),
    );
    expect(result, isNull);
    expect(
      logs,
      contains(
        allOf(
          contains('event=agent.document_worker.degraded'),
          contains('name=pdf_font_load'),
          contains('errorCode=async_read_failed'),
          contains('errorRuntimeType=StateError'),
        ),
      ),
    );
    expect(logs.join('\n'), isNot(contains('private-canary')));
  });
}

String _pdfStreams(List<int> bytes) {
  final pdf = latin1.decode(bytes);
  return RegExp(r'<<(.*?)>>\s*stream\r?\n(.*?)\r?\nendstream', dotAll: true)
      .allMatches(pdf)
      .map(
        (match) => latin1.decode(
          match[1]!.contains('/FlateDecode')
              ? zlib.decode(latin1.encode(match[2]!))
              : latin1.encode(match[2]!),
        ),
      )
      .join('\n');
}
