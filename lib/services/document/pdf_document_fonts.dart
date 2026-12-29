// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:pdf/widgets.dart' as pw;

import '../../core/errors/exceptions.dart';
import '../logging/log_fields.dart';

/// Asset failures propagate to buildPdf, the document failure reporting owner.
final class PdfFontAssetLoadException with LoggableError implements Exception {
  const PdfFontAssetLoadException(this.cause);

  final Object cause;

  @override
  String get errorCode => AppErrorCode.asyncReadFailed;

  @override
  Map<String, LogValue> get fields => {
    'check': LogValue.token('pdf_font_assets'),
    'errorRuntimeType': LogValue.errorType(cause),
  };

  @override
  String toString() => 'PdfFontAssetLoadException: PDF font assets unavailable';
}

/// Cache bytes rather than document-bound Font objects, so concurrent documents
/// keep independent font registrations and do not retain a previous document.
final class PdfDocumentFonts {
  PdfDocumentFonts({AssetBundle? bundle}) : _bundle = bundle ?? rootBundle;

  static final bundled = PdfDocumentFonts();

  static const assetPaths = [
    'assets/fonts/Inter-Regular.ttf',
    'assets/fonts/Inter-Bold.ttf',
    'assets/fonts/pdf/NotoSansArabic-Regular.ttf',
    'assets/fonts/pdf/NotoSansHebrew-Regular.ttf',
    'assets/fonts/pdf/NotoSansDevanagari-Regular.ttf',
    'assets/fonts/pdf/NotoSansThai-Regular.ttf',
    'assets/fonts/pdf/NotoSansSC-Regular.ttf',
    'assets/fonts/pdf/NotoSansKR-Regular.ttf',
  ];

  final AssetBundle _bundle;
  Future<List<ByteData>>? _bytes;

  Future<List<ByteData>> _load() async {
    try {
      // Asset bundles may return SynchronousFuture, which Future.wait cannot
      // collect safely. Await each asset while preserving the stack order.
      return [for (final asset in assetPaths) await _bundle.load(asset)];
    } catch (error) {
      // The tool boundary logs this categorical error; never use Helvetica.
      throw PdfFontAssetLoadException(error);
    }
  }

  /// Fallbacks are split character by character by pdf 3.12.0, before Arabic
  /// shaping. Keep the dominant script in the base font's contiguous span.
  static pw.TextStyle paragraphStyle(pw.ThemeData theme, String paragraph) {
    final style = theme.defaultTextStyle;
    final fonts = [style.fontNormal!, ...style.fontFallback];
    final counts = List.filled(fonts.length, 0);
    for (final rune in paragraph.runes) {
      final index = _scriptFontIndex(rune);
      if (index != null) counts[index]++;
    }
    var dominant = 0;
    for (var index = 1; index < counts.length; index++) {
      if (counts[index] > counts[dominant]) dominant = index;
    }
    if (dominant == 0) return style;
    return style.copyWith(
      fontNormal: fonts[dominant],
      fontBold: fonts[dominant],
      fontItalic: fonts[dominant],
      fontBoldItalic: fonts[dominant],
      fontFallback: [
        for (var index = 0; index < fonts.length; index++)
          if (index != dominant) fonts[index],
      ],
    );
  }

  // Indices follow the regular-font order in loadTheme. Characters outside
  // the supported script ranges do not vote.
  static int? _scriptFontIndex(int rune) {
    bool inRange(int start, int end) => rune >= start && rune <= end;
    if (inRange(0x0600, 0x06ff) ||
        inRange(0x0750, 0x077f) ||
        inRange(0x0870, 0x08ff) ||
        inRange(0xfb50, 0xfdff) ||
        inRange(0xfe70, 0xfeff)) {
      return 1;
    }
    if (inRange(0x0590, 0x05ff) || inRange(0xfb1d, 0xfb4f)) return 2;
    if (inRange(0x0900, 0x097f) || inRange(0xa8e0, 0xa8ff)) return 3;
    if (inRange(0x0e00, 0x0e7f)) return 4;
    if (inRange(0x1100, 0x11ff) ||
        inRange(0x3130, 0x318f) ||
        inRange(0xa960, 0xa97f) ||
        inRange(0xac00, 0xd7ff)) {
      return 6;
    }
    if (inRange(0x2e80, 0x312f) ||
        inRange(0x31a0, 0x31ff) ||
        inRange(0x3400, 0x4dbf) ||
        inRange(0x4e00, 0x9fff) ||
        inRange(0xf900, 0xfaff) ||
        inRange(0xff66, 0xff9f) ||
        inRange(0x20000, 0x323af)) {
      return 5;
    }
    if (inRange(0x41, 0x5a) ||
        inRange(0x61, 0x7a) ||
        inRange(0x00c0, 0x02af) ||
        inRange(0x0400, 0x052f) ||
        inRange(0x1e00, 0x1eff) ||
        inRange(0x2de0, 0x2dff) ||
        inRange(0xa640, 0xa69f)) {
      return 0;
    }
    return null;
  }

  Future<pw.ThemeData> loadTheme() async {
    final bytes = await (_bytes ??= _load());
    return pw.ThemeData.withFont(
      base: pw.Font.ttf(bytes[0]),
      bold: pw.Font.ttf(bytes[1]),
      fontFallback: bytes.skip(2).map(pw.Font.ttf).toList(growable: false),
    );
  }
}
