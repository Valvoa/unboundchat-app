# Citation formats per output target

The ledger is format-agnostic: `Sources.render({style: ...})` emits the block,
this file says where it goes and what the inline marker looks like.

## Markdown / chat answers

Inline `[n]` immediately after the sentence. Block at the end:

```
## Sources

[1] https://example.com/a — Page title
[2] https://example.com/b
```

`style: 'plain'` gives a bare `Sources:` header for chat replies where a
markdown heading would be noise.

## PDF (`pdf` skill)

The PDF document tool takes plain text, so keep numeric `[n]` markers in the
body and end with the plain Sources block (`style: 'plain'`). For a
bibliography-shaped export, `style: 'bibtex'` writes `@misc` entries keyed
`source<N>`.

Do not mix numbering systems: either numeric `[n]` + a Sources section, or
`\cite{}` + BibTeX. Two systems in one document is worse than none.

## Word (.docx, `docx` skill)

Keep the markdown draft as the source of truth so `verify` still works on it,
then generate the .docx from that text. The Word document tool writes plain
paragraphs, so keep inline `[n]` markers and a final Sources section; if the
user needs real Word footnotes, tell them the generated file uses a numbered
Sources list instead.

## Slides (.pptx, `powerpoint` skill)

Inline `[n]` in the bullet, one "Sources" slide at the end rendered with
`style: 'plain'`. Never put a URL in a body bullet — it wrecks the layout and
can't be clicked in a projected deck.

## Spreadsheets (.xlsx)

Add a `source` column holding the id, plus a `Sources` sheet built from
`render` with `style: 'plain'`. Do not paste URLs into data cells.

## Wiki / multi-page output (`llm-wiki`)

Per-page Sources block, ids shared across pages from one ledger. Because ids
are ledger identities, `[7]` means the same page everywhere in the wiki — that
consistency is the reason not to reset the ledger between pages of one build.
Give a long-lived wiki its own ledger path (for example
`/home/wiki/.citations/ledger.json`) instead of the per-chat default.

## Research reports (`deep-research`)

One ledger for the whole report, shared by every subagent (pass the same
`ledger` path in each child's context). Render with `replaceIn` on the report
file, then `verify` with `minCoverage`.

## Code and config artifacts

No citations inside generated code. If provenance matters, put it in a doc
header or the accompanying message — not in comments scattered through source.
