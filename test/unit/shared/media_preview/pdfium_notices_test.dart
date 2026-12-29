// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Flutter's licence separator: 80 hyphens on their own line.
final _separator = '\n${'-' * 80}\n';

/// Every licence that ships inside the PDFium binaries the app bundles, in
/// file order. pdfium_dart's own MIT licence comes first because Flutter
/// reads a package's NOTICES instead of its LICENSE.
const _components = [
  'pdfium_dart',
  'pdfium',
  'pdfium-binaries',
  'abseil',
  'agg23',
  'catapult',
  'cpu_features',
  'cpu_features',
  'fast_float',
  'freetype',
  'icu',
  'lcms',
  'libjpeg_turbo',
  'libjpeg_turbo',
  'libopenjpeg',
  'libpng',
  'libtiff',
  'libunwind',
  'llvm-libc',
  'simdutf',
  'zlib',
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the vendored NOTICES parse the way Flutter splits them', () {
    final notices = File('third_party/pdfium_dart/NOTICES').readAsStringSync();
    expect(notices, isNot(contains('\r')));
    final parts = notices.split(_separator);
    final names = <String>[];
    final texts = <String, String>{};
    for (final part in parts) {
      // LicenseCollector: the package names run up to the first blank line.
      final split = part.indexOf('\n\n');
      expect(split, greaterThan(0), reason: part.split('\n').first);
      final name = part.substring(0, split);
      final text = part.substring(split + 2).trim();
      expect(text, isNotEmpty, reason: name);
      names.add(name);
      texts[name] = '${texts[name] ?? ''}$text';
    }
    expect(names, _components);
    expect(texts['pdfium'], contains('Copyright 2014 The PDFium Authors'));
    expect(texts['pdfium'], contains('Redistributions in binary form'));
    expect(texts['pdfium-binaries'], contains('Benoit Blanchon'));
    expect(texts['pdfium_dart'], contains('The MIT License'));
    // Transcoded from the archive's Latin-1 without losing the sign.
    expect(texts['freetype'], contains('copyright © <year> The FreeType'));
    expect(texts['cpu_features'], contains('For files in the `ndk_compat`'));
  });

  test('the app licence page lists PDFium and what it ships', () async {
    // Flutter bundles every package's NOTICES into the app's NOTICES.Z, which
    // ServicesBinding parses for the licence page. The test binding skips
    // that registration, so the bundled file is read and parsed the same way.
    final bundled = await rootBundle.load('NOTICES.Z');
    final notices = utf8.decode(gzip.decode(bundled.buffer.asUint8List()));
    final entries = [
      for (final license in notices.split(_separator))
        if (license.indexOf('\n\n') case final split when split >= 0)
          LicenseEntryWithLineBreaks(
            license.substring(0, split).split('\n'),
            license.substring(split + 2),
          ),
    ];
    final packages = {for (final entry in entries) ...entry.packages};
    expect(packages, containsAll(_components.toSet()));
    final pdfium = entries.firstWhere(
      (entry) => entry.packages.contains('pdfium'),
    );
    expect(
      pdfium.paragraphs.map((paragraph) => paragraph.text).join('\n'),
      contains('The PDFium Authors'),
    );
  });
}
