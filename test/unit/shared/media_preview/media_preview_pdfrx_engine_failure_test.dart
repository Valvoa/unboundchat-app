// SPDX-License-Identifier: MIT
// Its own file: pointing PDFium at a missing library breaks the engine for
// the rest of the test process, which is exactly the state under test.
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart' show Pdfrx;
import 'package:unboundchat/shared/widgets/media_preview/media_preview_pdf.dart';
import 'package:unboundchat/shared/widgets/media_preview/media_preview_pdfrx.dart';

import '../../../fixtures/pdf/pdf_fixtures.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('a PDFium that cannot load is an engine failure, not a bad '
      'file', (tester) async {
    // What a bundle without its native library looks like to the preview.
    Pdfrx.pdfiumModulePath = '/nonexistent/libpdfium.so';
    final failure = await tester.runAsync(() async {
      try {
        final document = await const PdfrxMediaPreviewPdfEngine().open(
          pdfWithPages(const [(595, 842)]),
        );
        await document.dispose();
      } on MediaPreviewPdfOpenException catch (error) {
        return error;
      }
      return null;
    });

    expect(failure?.reason, MediaPreviewPdfFailure.engineFailed);
    expect(failure?.reason.logToken, 'engine_failed');
  });
}
