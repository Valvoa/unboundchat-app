// UnboundChat patch (pdfrx_engine): small PDFs for the patch tests, built in
// code so every byte that matters sits next to the test that relies on it.
import 'dart:convert';
import 'dart:typed_data';

/// A PDF whose object `n` is `objects[n - 1]`, with a correct cross-reference
/// table, so PDFium never needs to repair it.
Uint8List buildPdf(List<String> objects, {String trailerExtra = ''}) {
  final out = BytesBuilder();
  void write(String text) => out.add(latin1.encode(text));

  write('%PDF-1.7\n');
  final offsets = <int>[];
  for (var index = 0; index < objects.length; index++) {
    offsets.add(out.length);
    write('${index + 1} 0 obj\n${objects[index]}\nendobj\n');
  }
  final xref = out.length;
  write('xref\n0 ${objects.length + 1}\n0000000000 65535 f \n');
  for (final offset in offsets) {
    write('${offset.toString().padLeft(10, '0')} 00000 n \n');
  }
  write(
    'trailer\n<< /Size ${objects.length + 1} /Root 1 0 R $trailerExtra>>\n'
    'startxref\n$xref\n%%EOF\n',
  );
  return out.takeBytes();
}

/// One page per entry of [sizes], each `(width, height)` in points.
///
/// A null entry is a page-tree slot that refers to an object that does not
/// exist, so PDFium counts that page but cannot load it. [declaredCount]
/// replaces the root `/Count`, which PDFium trusts below its own maximum.
Uint8List pdfWithPages(List<(int, int)?> sizes, {int? declaredCount}) {
  final pages = <String>[];
  final kids = <String>[];
  for (final size in sizes) {
    if (size == null) {
      kids.add('999 0 R');
      continue;
    }
    pages.add('<< /Type /Page /Parent 2 0 R /MediaBox [0 0 ${size.$1} ${size.$2}] >>');
    kids.add('${pages.length + 2} 0 R');
  }
  return buildPdf([
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [${kids.join(' ')}] /Count ${declaredCount ?? sizes.length} >>',
    ...pages,
  ]);
}

/// One A4 page behind the standard security handler (RC4, revision 2) with
/// the user password `secret`, so opening it without a password fails.
///
/// `/O` and `/U` were derived once for this `/ID` and `/P` (owner password
/// `owner`), exactly as the app's own fixture derives them.
Uint8List pdfWithUserPassword() {
  const id = '030a11181f262d343b424950575e656c';
  return buildPdf([
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 595 842] >>',
    '<< /Filter /Standard /V 1 /R 2 '
        '/O <92fe0f4454ad4c9644693f33c07cb54f587dce1e2682fe9ecea6107a1ef630dd> '
        '/U <cc24ad7d20732492a77269cc9db17e301e7d38101259e1726747c1b150bc9902> '
        '/P -44 >>',
  ], trailerExtra: '/Encrypt 4 0 R /ID [<$id> <$id>] ');
}

/// [length] bytes that start like a PDF and hold nothing else.
Uint8List notAPdf(int length) => Uint8List(length)..setAll(0, latin1.encode('%PDF-1.7\n'));
