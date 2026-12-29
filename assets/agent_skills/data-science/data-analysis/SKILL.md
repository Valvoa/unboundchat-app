---
name: data-analysis
description: "Use when analysing a table, CSV or spreadsheet of data."
version: 0.1.0
author: UnboundChat
license: MIT
metadata:
  hermes:
    tags: [Data, Analysis, CSV, Statistics, Tables]
    related_skills: [xlsx, tracker, summarize]
  unboundchat:
    source: unboundchat
---

# Data Analysis

Answer questions about tabular data with computed, checkable numbers: load
the table, profile it, clean it with a written log of every change, compute in
`execute_code`, and present the result with the caveats that matter. It
replaces the old Analyst persona and the "Analyze table", "Inspect workbook",
"Clean messy data" and "Summarize workbook" recipes. `scripts/table.js` does
the parsing, profiling and grouping.

## When to Use

- "What's in this spreadsheet?", "total by month", "which region grew
  fastest", "find outliers", "clean this export", "compare these two lists".
- Any answer that depends on arithmetic over more than a handful of values.
- Don't use for: reading or producing the file format itself (`xlsx`) or
  personal logs (`tracker`), though both hand their numbers to this method.

## How to Run

Load the helper with `skill_view(name='data-analysis',
file_path='scripts/table.js')`, put its source at the top of the
`execute_code` source, then:

```js
// <contents of scripts/table.js>
const rows = Table.parseCsv(await tools.read_file({path: '/chat/attachments/sales.csv'}));
console.log(rows.length, 'rows');
console.log(JSON.stringify(Table.profile(rows), null, 1));
console.log(Table.markdown(Table.groupBy(rows, ['region'],
    {revenue: 'sum', orders: ['order_id', 'distinct']})));
```

For `.xlsx`, use `tools.read_file({path, encoding:'base64'})`, decode
`content_base64`, then `XLSX.read(bytes, {type:'array'})` and
`XLSX.utils.sheet_to_json(sheet, {defval:null})`. Keep profiling and
arithmetic in `execute_code`; see `xlsx` for a full example. To export an
Excel result, use `XLSX.utils.aoa_to_sheet(Table.toGrid(rows))`, add it to
a workbook, then send `XLSX.write(book, {bookType:'xlsx', type:'base64'})`
to `tools.write_file({path, content_base64})`.

## Procedure

1. **Restate the question as a computation.** Name the metric, the grouping,
   the filter and the period ("sum of `amount` by calendar month, 2025,
   excluding refunds"). If a definition is ambiguous (gross vs net, order
   date vs ship date), ask with `clarify` or state your choice. Done when the
   computation could be written as one line.
2. **Load and profile.** Parse the file and run `Table.profile`. Report the
   row count, the columns you will use, their types, blanks and ranges. Look
   for: totals or subtotal rows inside the data, duplicate header rows,
   mixed units or currencies, text in number columns, impossible values.
   Done when you know every data-quality issue that affects the question.
3. **Clean with a log.** Apply only the fixes the question needs (drop the
   totals row, parse `1.234,56`, unify date formats, dedupe on a key). Print
   a cleaning log: each rule and how many rows it touched. Never delete rows
   silently. Done when the log accounts for every excluded row.
4. **Compute in code.** All arithmetic happens in `execute_code`, never in
   your head. Print intermediate counts so each step can be checked. For
   comparisons, compute both absolute and relative change. Done when the
   printed result answers the computation from step 1.
5. **Cross-check.** Reconcile with something independent: grand total vs the
   sum of groups, row counts before and after cleaning, a spot check of two
   raw rows, a total printed in the source file. Done when the check passes or
   the mismatch is explained.
6. **Present.** Lead with the answer in a sentence, then a small table
   (`Table.markdown`), then the caveats that could change the conclusion
   (cleaning choices, missing data, small samples). Say "correlation" when
   that is all you have. Offer the cleaned data as a CSV (`Table.toCsv` →
   `write_file`) or an Excel file (`Table.toGrid` → `XLSX` → `write_file`).

## Pitfalls

- **Totals rows** inside the data double every sum.
- **Locale numbers**: `1.234` may be one thousand; `Table.toNumber` handles
  common formats — check the profile's `nonNumeric` count anyway.
- **Mixed currencies or units** cannot be summed; convert with a stated,
  dated rate or report them separately.
- **Averages of averages** are wrong when group sizes differ; recompute from
  rows.
- **Small groups** swing percentages wildly; show the counts next to rates.
- **Truncated reads**: large files come back in pages; loop over
  `read_file` pages (`offset`) before computing, and print the row count.
- **Personal data**: keep analysis output to aggregates unless the user asks
  for rows.

## Verification

- [ ] The profile and the cleaning log were shown or summarised.
- [ ] Every number in the answer was printed by `execute_code`.
- [ ] One independent cross-check passed.
- [ ] Caveats that could change the conclusion are stated.
