---
name: xlsx
description: "Use when reading or creating Excel .xlsx files or CSVs."
version: 1.1.0
author: Nous Research, adapted for UnboundChat
license: MIT
metadata:
  hermes:
    tags: [excel, spreadsheet, xlsx, csv, productivity]
    category: productivity
    related_skills: [data-analysis, docx, pdf, powerpoint]
  unboundchat:
    source: "hermes-agent@6f7a7991 skills/productivity/xlsx"
---

# Xlsx Skill

Read Excel workbooks and CSVs, compute over their data, and deliver new
`.xlsx` or `.csv` files. `execute_code` provides SheetJS as `XLSX` when the
script names it. Read and write workbook bytes as base64 through the file
tools. Save derived work under a new name.

## When to Use

- The user attaches or points at a `.xlsx`/`.csv` and asks what is in it.
- A report, table or export should be delivered as a spreadsheet.
- Converting between CSV and XLSX, or cleaning a sheet into a new file.
- Not for: analysis methodology (profiling, cleaning rules, statistics) —
  load `data-analysis` for that and use this skill for the file handling.
- Not for legacy `.xls` binaries: ask the user to re-save as `.xlsx` or CSV.

## Prerequisites

- `tools.read_file({path, encoding: 'base64'})` returns `content_base64`
  for a workbook (max 8 MB). Normal `read_file` extracts sheet text.
- `tools.write_file({path, content_base64})` writes `.xlsx` bytes (max 8 MB).
  `write_file` writes `.csv` text directly.

## How to Run

```js
const source = await tools.read_file({path:'/chat/attachments/sales.xlsx', encoding:'base64'});
const bytes = Uint8Array.from(atob(source.content_base64), c => c.charCodeAt(0));
const book = XLSX.read(bytes, {type:'array'});
const rows = XLSX.utils.sheet_to_json(book.Sheets[book.SheetNames[0]], {defval:null});
console.log(rows.length, 'rows');
const result = XLSX.utils.book_new();
XLSX.utils.book_append_sheet(result, XLSX.utils.json_to_sheet(rows), 'Data');
const output = XLSX.write(result, {bookType:'xlsx', type:'base64'});
await tools.write_file({path:'/chat/sales-copy.xlsx', content_base64:output});
```

## Quick Reference

| Task | How |
|---|---|
| Sheet names + first rows | `read_file` on the workbook |
| Large CSV | `read_file` with `offset`/`limit`, or `tools.read_file` inside `execute_code` and parse there |
| Totals, filters, pivots | `execute_code` (never mental arithmetic) |
| New workbook | `XLSX.utils.book_new`, `book_append_sheet`, `XLSX.write` |
| CSV export | `write_file` to `/chat/<name>.csv` |
| Cleaned copy of a user file | new file name (`<name>-cleaned.xlsx`), never overwrite the original |

## Procedure

1. **Inspect.** Read workbook bytes and parse with `XLSX.read`. Note sheet names, header rows,
   units, blank or merged header cells, and totals rows that must not be
   double-counted. Done when you can name every column you will use.
2. **Compute in `execute_code`.** Convert sheet rows with `XLSX.utils.sheet_to_json`, coerce numbers explicitly (strip currency
   symbols, handle `1.234,56` vs `1,234.56`), and print the result rows as
   JSON. Done when printed totals reconcile with any totals row in the source.
3. **Shape the output.** One header row, one record per row, ISO dates
   (`2026-01-31`), numbers without thousands separators, units in the header
   (`Revenue (EUR)`). Put assumptions and method in a separate `Notes` sheet.
4. **Write.** Build a workbook with `XLSX`, then send its base64 bytes to
   `tools.write_file`. Write `.csv` as UTF-8 text. Use a new file name.
5. **Tell the user what is not carried over**: formulas are written as
   computed values, and styling, charts, merged cells, comments, data
   validation and protection from the source are not preserved.

## Pitfalls

- **Formulas.** The generated workbook contains values, not formulas. If the
  user needs live formulas, give them the formula text in the Notes sheet or
  the chat so they can paste it.
- **Extracted text is not the cell grid.** Use raw bytes when cell structure
  matters; confirm column alignment on a few rows before computing.
- **Totals rows** inside the data double-count in sums; drop them explicitly.
- **CSV locale traps.** European exports often use `;` delimiters and
  decimal commas; detect the delimiter from the header line.
- **Dates.** Excel serial numbers (e.g. `45321`) may appear in extracted
  text; convert with `new Date(Date.UTC(1899, 11, 30) + n * 86400000)`.
- Sheet names are capped at 31 characters and reject `[ ] : * ? / \`.
- **Row limits.** Very large sheets exceed tool payload limits; aggregate in
  `execute_code` and write the summary, or split into several files.

## Verification

- [ ] Re-read the written file with `read_file` and compare a few rows and
      the totals with what `execute_code` printed.
- [ ] Header names, units and sheet names are as intended.
- [ ] The user was told which workbook features were not preserved.
