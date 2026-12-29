---
name: pdf
description: "Use when reading PDFs, scanned pages, or making a PDF."
version: 1.1.0
author: Nous Research, adapted for UnboundChat
license: MIT
metadata:
  hermes:
    tags: [pdf, documents, ocr, extraction, productivity]
    category: productivity
    related_skills: [docx, document-to-action-items, summarize, arxiv]
  unboundchat:
    source: "hermes-agent@6f7a7991 skills/productivity/pdf"
---

# PDF Skill

Read text-layer PDFs with the bundled PDF.js library in `execute_code`.
Use OCR for scans and `document_write` for new PDFs when those tools are
advertised. Existing-page editing, signing and encryption are unavailable.

## Local text-layer PDF

Normal `read_file` returns `type: binary_document` for PDFs, not extracted
text. In `execute_code`, request base64 bytes through `tools.read_file`.
A script mentioning `PDFJS` loads the bundled module automatically; no
package installation, network access or custom import is needed.

```js
const source = await tools.read_file({
  path: '/chat/attachments/report.pdf', encoding: 'base64'
});
if (typeof source.content_base64 !== 'string') {
  throw new Error('PDF bytes unavailable; inspect read_file result');
}
const bytes = Uint8Array.from(atob(source.content_base64), c => c.charCodeAt(0));
const doc = await PDFJS.getDocument({data: bytes}).promise;
try {
  // Read a bounded batch; change firstPage for the next batch.
  const firstPage = 1;
  const lastPage = Math.min(doc.numPages, firstPage + 19);
  const pages = [];
  for (let n = firstPage; n <= lastPage; n++) {
    const page = await doc.getPage(n);
    const text = await page.getTextContent();
    // PDF.js supplies word spaces; font changes can split a single number.
    const lines = text.items.map(item =>
      item.str + (item.hasEOL ? '\n' : '')
    ).join('');
    pages.push('## Page ' + n + '\n' + (lines.trim() || '[No readable text layer]'));
  }
  await tools.write_file({
    path: '/chat/extract/report-pages-' + firstPage + '.md',
    content: pages.join('\n\n')
  });
  print(JSON.stringify({pages: doc.numPages, firstPage, lastPage}));
} finally {
  await doc.destroy();
}
```

File RPC results are objects: check their fields before reading `.length`
or accessing nested data. Binary reads are limited to 8 MB and each code
cell starts fresh. Reload the bytes in later cells. Save each extracted
batch and keep page numbers with quoted facts. Current native and Linux
sandboxes count approval time in the work budget until whole-execution
suspension can be proved; use small extraction batches. Complete only when every
relevant page has been read or explicitly identified as unreadable.

## Remote PDF

1. Call `web_extract` on the URL once and inspect its status and fallback.
   The on-device extractor returns `needs_server_fetch` for PDF documents;
   it does not convert them to text.
2. If a server web-fetch tool is advertised and the response names that
   fallback, use it. Its availability depends on the selected provider and
   model. Check that returned evidence covers the needed pages.
3. Otherwise use an already available local PDF with the workflow above,
   an equivalent primary HTML source, or request an attached PDF. Report
   the missing evidence when none of these options is available. Repeating
   `web_extract` on the same unsupported PDF does not add evidence.

## Scanned or protected PDF

Low or empty page text is a reason to inspect the page, not evidence that
its contents are blank. If `ocr_extract` is advertised, call it with the
workspace PDF path and a purpose naming the required pages or fields.
Use an advertised vision tool for an existing page image; PDF.js text
extraction does not itself produce page images. If neither route is
available, request an image or an unlocked, text-layer copy as appropriate.
Label OCR results and verify amounts, dates and IDs against the source.

## Tables and new PDFs

PDF text is not a cell grid. Preserve page references, reconstruct rows in
`execute_code`, and check column alignment on representative source cells.
For a new PDF, inspect the advertised `document_write` schema and pass
`format: 'pdf'`, a new `/chat/...pdf` path, and the document specification.
Verify the returned file exists, then re-extract its text with the local
PDF.js workflow. This workflow verifies text, not visual layout.

Text-layer order can interleave columns, headers and footnotes. Read the
surrounding passage before relying on a quote. Filled form values may be
absent from the text layer; use a flattened copy or OCR when necessary.

Superscripts and subscripts can flatten into neighboring digits. Inspect the
source page or item geometry before relying on a mathematical quantity;
extracted text does not reconstruct math layout.
