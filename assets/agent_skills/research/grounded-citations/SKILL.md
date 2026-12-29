---
name: grounded-citations
description: "Use when an answer or file rests on fetched sources."
version: 1.2.0
author: Hermes Agent + Teknium, adapted for UnboundChat
license: MIT
metadata:
  hermes:
    tags: [Research, Citations, Grounding, Sources, Web, Reports]
    category: research
    related_skills: [arxiv, deep-research, web-research, pdf, blocked-page-recovery]
  unboundchat:
    source: "hermes-agent@6f7a7991 skills/research/grounded-citations"
---

# Grounded Citations

Every claim taken from an outside source gets an inline numbered citation and a
`Sources:` list, Perplexity-style. A ledger script owns the `url → [n]` mapping
so the numbers and URLs come from retrieval, never from memory — the model only
ever emits small integers it was handed.

For high-stakes work the same ledger doubles as a fact-checking chain: verbatim
quotes are attached to each source (rejected unless they literally appear in
the fetched page text), claims from model knowledge are flagged `[unverified]`,
and `verify` with `evidence: true` fails any draft whose cited sources carry no
evidence.

This skill covers answers in chat, written documents (markdown, PDF, docx,
slides), and research reports. For academic paper discovery use the `arxiv`
skill, which feeds this one.

## When to Use

Use whenever an answer or artifact rests on information you fetched rather than
knew:

- Research, comparisons, news summaries, "what is the current state of X"
- Any deliverable you write to a file that quotes, paraphrases, or reports
  outside facts — reports, briefs, docs, decks, wiki pages
- Fact-finding where the user will want to check your work
- Multi-source synthesis where conflicting sources must be attributed

Skip inline citations when the retrieval is incidental to another task — a
quick lookup mid-task, casual conversation, creative writing. Mention a URL
only if the user would plausibly want the link.

## Prerequisites

None beyond the standard toolset. `scripts/sources.js` is plain JavaScript with
no imports; it runs inside `execute_code` and reads/writes the ledger through
`tools.read_file` / `tools.write_file`. Retrieval comes from `web_search`,
`web_extract`, `browser_navigate`, files, or connectors.

Ledger location: `/chat/.citations/ledger.json` (this chat). Pass
`{ledger: '<path>'}` to any call to use another file — a shared path for
subagents, or `/home/...` for a long-lived wiki.

## How to Run

Load the script once per `execute_code` call: read it with
`skill_view(name='grounded-citations', file_path='scripts/sources.js')` and put
its full text at the top of the `execute_code` source, followed by your calls.
Only printed output comes back, and every command prints what it did.

```js
// <contents of scripts/sources.js>
await Sources.reset();                                     // clean ledger
await Sources.add('https://example.com/a', {title: 'A'});  // prints: [1] ...
await Sources.add(['https://example.com/b', 'https://example.com/c']);
await Sources.list();                                      // ledger table
await Sources.render({citedIn: '/chat/draft.md'});         // Sources block
await Sources.verify('/chat/draft.md');                    // catch bad citations
```

`add` is idempotent and URL-normalized: the same page always returns the same
id within a ledger, so ids stay stable across many search/extract rounds.

## Quick Reference

| Action | Call |
|---|---|
| Fresh ledger for a new task | `Sources.reset()` |
| Register a source, get its id | `Sources.add(url, {title})` |
| Register several at once | `Sources.add([url1, url2])` |
| Register from a tool result | `Sources.ingest(await tools.web_search({...}))` |
| Attach verbatim evidence | `Sources.quote(id, 'exact wording', {fromFile: '/chat/page1.md'})` or `{evidence: pageText}` |
| Show ledger | `Sources.list()` / `Sources.list({json: true})` |
| Render the Sources block | `Sources.render({style, only: '1,3,5-7'})` — styles `markdown`, `plain`, `footnotes`, `bibtex`, `evidence` |
| Render only what a draft cites | `Sources.render({citedIn: path})` |
| Rewrite a draft's Sources block in place | `Sources.render({replaceIn: path})` |
| Check a draft's citations | `Sources.verify(path, {strict, minCoverage: 0.6, evidence})` |
| Check text not yet in a file | `Sources.verify(null, {text: draft})` |

## Procedure

① **Reset the ledger** at the start of a task that will produce a grounded
answer or document. Skip the reset when continuing work whose ids are already
in a draft — reusing the ledger keeps the numbering stable.

② **Register every source at retrieval time.** After each `web_search` /
`web_extract` / `browser_navigate`, pass the URLs to `Sources.add` (or call
the retrieval tool from `execute_code` and hand its result to
`Sources.ingest`). Do this *before* writing prose. Registering later, from
memory, is the failure mode this skill exists to prevent.

③ **Write cite-while-drafting.** Place the bracketed id(s) immediately after
each sentence the source supports:

```
Ice floats because it is less dense than liquid water.[1][2]
```

- No space before the bracket; each id in its own brackets.
- Max 3 ids per sentence. Cite per sentence, not one dump at the end.
- Only ids the ledger returned. Never invent an id or a URL.
- Claims from your own knowledge get no citation.
- Conflicting sources: present both readings, each with its own id.
- Quote exact figures, dates, and names as the source states them; flag gaps
  explicitly ("no source found for X") instead of smoothing them over.

④ **Append the Sources block** with `Sources.render({replaceIn: '<draft>'})`
so the id → URL mapping is generated mechanically from the ledger, not
retyped. For non-markdown targets pick the matching `style` and follow
`references/citation-formats.md` for placement.

⑤ **Verify before delivering** — `Sources.verify('<draft>')` returns
`code: 1` on unknown ids, on a Sources block that disagrees with the ledger,
or (with `minCoverage`) on prose that is too thinly cited. Fix and re-run.

⑥ **Chat answers** follow the same steps with the draft in your reply:
register sources, cite inline, end with the rendered `Sources:` list. For a
short answer render with `Sources.render({only: '<ids>', style: 'plain'})`
instead of writing a file.

## Multi-Source Sweeps

"What are people saying about X" / "research X across the web" is not one
`web_search`. Fan out across source types, collect in parallel, then
synthesise with every claim attributed to where it came from:

| Source type | Route | What it adds |
|---|---|---|
| Open web | `web_search` → `web_extract` | official docs, articles, announcements |
| Community discussion | `web_search` with `site:reddit.com` / forum names → `web_extract` or `browser_navigate` | real user experience, complaints, workarounds |
| Blogs / releases / changelogs | `web_extract` on the site's feed or changelog page | dated primary posts, version history |
| Papers | the `arxiv` skill | primary research |
| Code | `web_search` with `site:github.com` | implementations, open bugs |

Register every URL from every route in the ledger as it arrives (step ②).
Keep opinion and measurement apart: a forum thread is evidence that users
*report* something, not that it is true; pair it with a primary source or
label it as sentiment. Report per-source coverage gaps ("Reddit search
returned nothing newer than March") rather than silently narrowing to what
worked.

## Fact-Checking Mode

For work where the reader must be able to check the chain — medical, legal,
financial, safety, disputed claims, or when the user asks for fact-checking —
upgrade from citations to evidence:

① **Attach a verbatim quote per source.** After extracting a page, save its
text to a file (`write_file` to `/chat/.citations/pages/<n>.md`) and attach
the sentence(s) that carry each claim:

```js
await Sources.quote(1, 'Ice is about 9% less dense than liquid water.',
    {fromFile: '/chat/.citations/pages/1.md'});
```

The quote is rejected unless it appears verbatim in the evidence text
(insensitive to whitespace, case, and markdown markup — inline links like
`_[ERAP1](https://…)_` in extracted text match the plain prose a reader sees),
so a paraphrase or misremembered figure cannot masquerade as evidence.
Copy-paste from the fetched text; never retype.

② **Flag model-knowledge claims with `[unverified]`.** A load-bearing claim
you could not source gets an explicit marker instead of a citation:

```
The refactor likely predates the 2.0 release.[unverified]
```

`minCoverage` counts `[unverified]` sentences as covered — the goal is
declared provenance for every claim, not a citation on every sentence. If a
key claim can be checked, check it; `[unverified]` is for what genuinely
cannot be, and a deliverable dominated by `[unverified]` markers should say so
in its summary.

③ **Cross-check disputed facts against a second independent source.** When
two sources disagree, cite both readings with their own ids and quotes, and
say which you weight and why. One source is reporting; two independent
sources are corroboration.

④ **Verify with the evidence gate and render the evidence block:**

```js
await Sources.verify('/chat/report.md', {evidence: true, minCoverage: 0.5});
await Sources.render({style: 'evidence', replaceIn: '/chat/report.md'});
```

`evidence: true` fails the draft if any cited source has no attached quote.
The `evidence` style prints each source's quotes beneath its URL, so the
deliverable shows claim → source → exact supporting text. `replaceIn` is
idempotent — safe to re-run after attaching more quotes. Both emit the heading
`## Sources` (`style: 'plain'` emits `Sources:`).

**What `minCoverage` counts.** Coverage is
`sentences with declared provenance / prose sentences`. A prose sentence is a
non-empty line fragment of 4+ words after the Sources block, headings (`#`),
table rows (`|`), and fenced code are dropped; blockquote markers are
stripped. Run `verify` without a threshold first and read the `info: stats:`
line to see the counts before picking a number.

## Pitfalls

- **Registering after writing.** The ledger must be populated from tool
  output, not reconstructed from the draft — that reintroduces exactly the
  hallucinated-URL risk the numbering removes.
- **Renumbering mid-task.** Never hand-edit ids in a draft. Ids are ledger
  identities; if a draft cites `[4]`, `[4]` must stay that source. Reset only
  between tasks.
- **Retyping URLs into the Sources block.** Always `render`. A hand-typed URL
  is an unverified claim.
- **Citing a search snippet as if you read the page.** A `web_search`
  description supports only what it literally says. `web_extract` the page
  when the claim needs the body.
- **Over-citing.** Three ids on a sentence is the ceiling.
- **Citing the ledger in code/config artifacts.** Source comments belong in
  prose deliverables and doc headers, not inside generated code.
- **Parallel subagents.** Give every child the same `ledger` path in its
  `delegate_task` context when their outputs get merged, or have children
  return URLs and register them yourself; otherwise ids collide. Run
  ledger-writing calls one at a time — the ledger has no lock.
- **Quoting from a snippet instead of the page.** Evidence quotes must come
  from extracted page text, not a search-result description.
- **Paraphrasing into a quote.** The verbatim check will reject it; find the
  actual sentence instead of rewording until something matches.
- **Using `[unverified]` as an escape hatch.** If most sentences carry it, the
  task needed more retrieval, not more markers.
- **Hand-editing the Sources block.** Use `render` with `replaceIn`; slicing
  the file yourself risks a stale or duplicated block that `verify` flags.

## Verification

```js
await Sources.verify('/chat/report.md', {strict: true, minCoverage: 0.5});
```

`citations OK` means: every `[n]` in the draft exists in the ledger, the
Sources block lists exactly the cited ids with the ledger's URLs, and the
cited share of prose sentences meets the threshold. Read the warnings even
when the result is OK — uncited registered sources usually mean a claim lost
its attribution during editing.
