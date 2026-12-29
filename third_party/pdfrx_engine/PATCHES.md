# Local patch registry

Base: pub.dev `pdfrx_engine` 0.4.7 (the version pdfrx 2.4.8 resolves).
Archive SHA-256:
`4399846809a75aed03881d8b8a19e5e70addd4b46b22fd94a0effd8859258f07`.
Retain the upstream license, version and public API; additions are listed
below. Every changed line carries `UnboundChat patch (pdfrx_engine)`.
Tests for all of them: `test/unboundchat_patches_test.dart` (real PDFium).

## A failed open releases its source

- File: `lib/src/native/pdfrx_pdfium.dart` (`openCustom`, `fromPdfDocument`).
- Upstream returned `_openByFunc(...)` unawaited inside `try`, so the catch
  that frees the source never ran when the open failed (wrong password,
  damaged file). Each failure leaked the native copy of the bytes (files up
  to 1 MiB) or the file access, whose read callback kept the caller's bytes
  alive (larger files). The audit measured +610 MB for 30 failed opens of
  20 MB.
- Both sites now `return await`. The source is released exactly once,
  through `_releaseOpenSourceOnce`: by the document's dispose once a document
  exists, and by the opener's catch otherwise. `fromPdfDocument` awaits the
  dispose of a document it gives up on, so the document is closed before its
  source is freed.
- `debugUnreleasedOpenSources` (`@visibleForTesting`) counts sources not yet
  released.

## A page PDFium cannot load is that page's own failure

- File: `lib/src/native/pdfrx_pdfium.dart` (`_loadPagesInLimitedTime`,
  `reloadPages`).
- For a page `FPDF_LoadPage` cannot load, `FPDFPage_GetRotation` returns -1,
  and `PdfPageRotation.values[-1]` threw. That stopped measuring every later
  page, and failed the open when it was the first page.
- Such a page is now a loaded page of size 0 and rotation 0.

## `Pdfrx.maxPageCount`

- Files: `lib/src/pdfrx.dart`, `lib/src/pdf_exception.dart`,
  `lib/src/native/pdfrx_pdfium.dart` (`fromPdfDocument`).
- Upstream builds one page object per declared page on the calling isolate;
  a 300-byte file declaring a million pages cost about 100 MB and 230 ms.
- When set, a document declaring more pages is closed and refused with the
  new `PdfTooManyPagesException` (a `PdfException`) before any page object is
  built. Null, the default, keeps upstream behaviour. Native engine only.

## Load errors are read on the loading thread

- File: `lib/src/native/pdfrx_pdfium.dart` (`_loadResult`,
  `pdfiumLoadErrorMayNeedPassword`, `_openByFunc`).
- Upstream called `FPDF_GetLastError` on the caller's isolate after the load
  ran on the worker. On Windows PDFium keeps the code in the thread's Win32
  last error, so upstream treated every Windows failure as a password error.
- The code is now read on the worker right after the load. Elsewhere only
  `FPDF_ERR_PASSWORD` asks for a password, as before. On Windows the VM may
  still reset the Win32 last error between calls, so `FPDF_ERR_FILE`,
  `FPDF_ERR_FORMAT` and `FPDF_ERR_SECURITY` now fail as damaged or
  unsupported, and any other code keeps the old password fallback. Not
  verified on a Windows machine yet.

## Package manifest and tests

- File: `pubspec.yaml`. `resolution: workspace` removed: this copy is a path
  override outside the pdfrx workspace and is resolved on its own by the
  vendored check. A `dependency_overrides` entry points `pdfium_dart` at
  `../pdfium_dart`, so the check tests the pinned PDFium hook instead of the
  hosted one, which downloads PDFium unverified. A dependency's overrides
  never reach the app.
- `test/assets/hello.pdf` (new, one page, 612 × 792 pt) replaces the pdfrx
  workspace asset `../pdfrx/example/viewer/assets/hello.pdf` that
  `test/pdf_document_test.dart` read. `test/utils.dart` puts its temporary
  directory under the system temp directory instead of `test/.tmp`.

## Verification

From the repository root: `dart run tool/check_vendored_packages.dart`.
