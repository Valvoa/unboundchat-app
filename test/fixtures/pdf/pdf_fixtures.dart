// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// Small, structurally valid PDFs for the real-engine preview tests.
///
/// Built here rather than checked in as binaries so every byte that matters
/// to a test (a page count, a media box, an old revision) is readable next to
/// the assertion it supports. Object `n` is `objects[n - 1]`; the
/// cross-reference offsets are computed, so PDFium needs no repair.
Uint8List buildPdf(
  List<String> objects, {
  Map<int, String> update = const {},
  String trailerExtra = '',
}) {
  final out = BytesBuilder();
  void write(String text) => out.add(latin1.encode(text));

  write('%PDF-1.7\n%\xe2\xe3\xcf\xd3\n');
  final offsets = <int>[];
  for (var index = 0; index < objects.length; index++) {
    offsets.add(out.length);
    write('${index + 1} 0 obj\n${objects[index]}\nendobj\n');
  }
  var xref = out.length;
  write('xref\n0 ${objects.length + 1}\n0000000000 65535 f \n');
  for (final offset in offsets) {
    write('${_offset(offset)} 00000 n \n');
  }
  final size = objects.length + 1;
  write(
    'trailer\n<< /Size $size /Root 1 0 R $trailerExtra>>\n'
    'startxref\n$xref\n%%EOF\n',
  );

  if (update.isNotEmpty) {
    // An incremental update: the replaced objects are appended, and the new
    // cross-reference section points back at the original one with /Prev.
    final updated = <int, int>{};
    for (final entry in update.entries) {
      updated[entry.key] = out.length;
      write('${entry.key} 0 obj\n${entry.value}\nendobj\n');
    }
    final previous = xref;
    xref = out.length;
    write('xref\n');
    for (final entry in updated.entries) {
      write('${entry.key} 1\n${_offset(entry.value)} 00000 n \n');
    }
    write(
      'trailer\n<< /Size $size /Root 1 0 R /Prev $previous $trailerExtra>>\n'
      'startxref\n$xref\n%%EOF\n',
    );
  }
  return out.takeBytes();
}

String _offset(int offset) => offset.toString().padLeft(10, '0');

String _page(double width, double height) =>
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 $width $height] >>';

/// One page per entry of [sizes], each `(width, height)` in points.
Uint8List pdfWithPages(List<(double, double)> sizes) {
  final kids = [for (var i = 0; i < sizes.length; i++) '${i + 3} 0 R'];
  return buildPdf([
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [${kids.join(' ')}] /Count ${sizes.length} >>',
    for (final (width, height) in sizes) _page(width, height),
  ]);
}

/// One page per entry of [sizes], where a null entry is a page PDFium cannot
/// load: its page-tree slot refers to an object that does not exist, so the
/// page is counted but never found.
Uint8List pdfWithUnloadablePages(List<(double, double)?> sizes) {
  final pages = <String>[];
  final kids = <String>[];
  for (final size in sizes) {
    if (size == null) {
      kids.add('999 0 R');
      continue;
    }
    pages.add(_page(size.$1, size.$2));
    kids.add('${pages.length + 2} 0 R');
  }
  return buildPdf([
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [${kids.join(' ')}] /Count ${sizes.length} >>',
    ...pages,
  ]);
}

/// One A4 page whose page tree claims [count] pages.
///
/// PDFium trusts a root `/Count` below its own limit of about a million, so
/// the document opens with [count] pages, every one after the first
/// unloadable.
Uint8List pdfDeclaringPages(int count) => buildPdf([
  '<< /Type /Catalog /Pages 2 0 R >>',
  '<< /Type /Pages /Kids [3 0 R] /Count $count >>',
  _page(595, 842),
]);

/// chatapp-2rxke: a two-page document that says "100" and "3" elsewhere.
///
/// Its outline declares `/Count 100`, and its first revision had a third
/// page that a later incremental save dropped from the page tree, so three
/// `/Type /Page` objects remain in the bytes. Only the active page tree is
/// true: two pages.
Uint8List pdfTwoPagesDeclaringHundred() => buildPdf(
  [
    '<< /Type /Catalog /Pages 2 0 R /Outlines 6 0 R >>',
    '<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>',
    _page(595, 842),
    _page(595, 842),
    _page(595, 842),
    '<< /Type /Outlines /First 7 0 R /Last 7 0 R /Count 100 >>',
    '<< /Title (Chapter) /Parent 6 0 R /Dest [3 0 R /Fit] >>',
  ],
  update: {2: '<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>'},
);

/// chatapp-8js6h: one 7,200 × 7,200 pt page (100 × 100 inches).
Uint8List pdfPosterPage() => pdfWithPages(const [(7200, 7200)]);

/// A parseable document whose page tree is empty.
Uint8List pdfWithNoPages() => buildPdf([
  '<< /Type /Catalog /Pages 2 0 R >>',
  '<< /Type /Pages /Kids [] /Count 0 >>',
]);

/// One A4 page behind the standard security handler (RC4, revision 2) with
/// the user password `secret`, so opening it without a password fails.
///
/// The document holds no strings or streams, so the handler's O and U
/// entries are the only encrypted data and the file stays this small.
Uint8List pdfWithUserPassword() {
  const permissions = -44;
  final id = List<int>.generate(16, (index) => index * 7 + 3);
  final ownerKey = md5.convert(_padPassword('owner')).bytes.sublist(0, 5);
  final owner = _rc4(ownerKey, _padPassword('secret'));
  final key = md5
      .convert([
        ..._padPassword('secret'),
        ...owner,
        ...[
          for (var shift = 0; shift < 32; shift += 8)
            (permissions >> shift) & 0xff,
        ],
        ...id,
      ])
      .bytes
      .sublist(0, 5);
  final user = _rc4(key, _passwordPadding);
  String hex(List<int> bytes) =>
      bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
  return buildPdf([
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    _page(595, 842),
    '<< /Filter /Standard /V 1 /R 2 /O <${hex(owner)}> '
        '/U <${hex(user)}> /P $permissions >>',
  ], trailerExtra: '/Encrypt 4 0 R /ID [<${hex(id)}> <${hex(id)}>] ');
}

/// The fixed padding of the PDF standard security handler (ISO 32000-1,
/// 7.6.3.3).
const _passwordPadding = <int>[
  0x28, 0xbf, 0x4e, 0x5e, 0x4e, 0x75, 0x8a, 0x41, //
  0x64, 0x00, 0x4e, 0x56, 0xff, 0xfa, 0x01, 0x08, //
  0x2e, 0x2e, 0x00, 0xb6, 0xd0, 0x68, 0x3e, 0x80, //
  0x2f, 0x0c, 0xa9, 0xfe, 0x64, 0x53, 0x69, 0x7a, //
];

List<int> _padPassword(String password) {
  final bytes = latin1.encode(password);
  return [...bytes, ..._passwordPadding].sublist(0, 32);
}

List<int> _rc4(List<int> key, List<int> data) {
  final state = List<int>.generate(256, (index) => index);
  var j = 0;
  for (var i = 0; i < 256; i++) {
    j = (j + state[i] + key[i % key.length]) & 0xff;
    final swap = state[i];
    state[i] = state[j];
    state[j] = swap;
  }
  final out = <int>[];
  var i = 0;
  j = 0;
  for (final byte in data) {
    i = (i + 1) & 0xff;
    j = (j + state[i]) & 0xff;
    final swap = state[i];
    state[i] = state[j];
    state[j] = swap;
    out.add(byte ^ state[(state[i] + state[j]) & 0xff]);
  }
  return out;
}
