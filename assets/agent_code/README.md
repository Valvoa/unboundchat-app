# execute_code sandbox assets

- `pdf.mjs`, `pdf.worker.mjs`: unmodified pdfjs-dist 5.6.205 (`build/`), Mozilla Foundation, Apache-2.0 (`LICENSE.pdfjs`). Used by `execute_code` to extract PDF text on device.
- `stdlib.js`: UnboundChat helpers exposed to `execute_code` scripts.
- `xlsx.full.min.js`: SheetJS Community Edition 0.20.3, Apache-2.0 (`LICENSE.sheetjs`). Loaded on demand for Excel workbook bytes in `execute_code`.
