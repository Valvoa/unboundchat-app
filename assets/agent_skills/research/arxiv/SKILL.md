---
name: arxiv
description: "Use when finding arXiv papers by topic, author or ID."
version: 1.0.0
author: Hermes Agent, adapted for UnboundChat
license: MIT
metadata:
  hermes:
    tags: [Research, Arxiv, Papers, Academic, Science, API]
    related_skills: [pdf, grounded-citations, deep-research]
  unboundchat:
    source: "hermes-agent@6f7a7991 skills/research/arxiv"
---

# arXiv Research

Search and retrieve academic papers from arXiv through its free API (no key),
and use Semantic Scholar for citation counts and related work. Fetching goes
through `web_extract`; `scripts/arxiv.js` builds the query URLs and turns the
Atom XML into clean results inside `execute_code`.

## When to Use

- "Find recent papers on X", "what has <author> published", "get paper 2402.03300"
- Building a reading list or related-work section
- Checking whether a paper was withdrawn or has a newer version

Don't use for: general web research (use `web-research`), or reading a PDF the
user already attached (use `read_file`).

## Prerequisites

None. `scripts/arxiv.js` is plain JavaScript with no imports. Load it with
`skill_view(name='arxiv', file_path='scripts/arxiv.js')` and put its source at
the top of the `execute_code` call.

## How to Run

```js
// <contents of scripts/arxiv.js>
const url = Arxiv.queryUrl({query: 'GRPO reinforcement learning', sort: 'date', max: 10});
const res = await tools.web_extract({urls: [url]});
const xml = ((res.results || [])[0] || {}).content || '';
console.log(Arxiv.format(Arxiv.parse(xml)));
```

If `web_extract` returns readable text instead of the raw Atom XML (some
extractors strip tags), `parse` finds no entries: read the returned text
directly, or open the URL with `browser_navigate` and use `browser_snapshot`.

## Quick Reference

| Action | Call |
|--------|------|
| Search by keywords | `Arxiv.queryUrl({query: 'transformer attention', max: 10})` |
| Newest first | add `sort: 'date'` (`relevance`, `date`, `updated`) |
| By author | `Arxiv.queryUrl({author: 'Yann LeCun', max: 5})` |
| By category | `Arxiv.queryUrl({category: 'cs.AI', sort: 'date'})` |
| Specific papers | `Arxiv.queryUrl({ids: ['2402.03300', '2401.12345']})` |
| Paging | add `start: 20` |
| Parse / print | `Arxiv.format(Arxiv.parse(xml))` |
| BibTeX | `Arxiv.bibtex(Arxiv.parse(xml).entries[0])` |
| Abstract page | `web_extract(urls=["https://arxiv.org/abs/2402.03300"])` |
| Full paper | `web_extract(urls=["https://arxiv.org/pdf/2402.03300"])` |

## Search Query Syntax

For hand-built queries (`queryUrl` covers the common cases):

| Prefix | Searches | Example |
|--------|----------|---------|
| `all:` | All fields | `all:transformer+attention` |
| `ti:` | Title | `ti:large+language+models` |
| `au:` | Author | `au:vaswani` |
| `abs:` | Abstract | `abs:reinforcement+learning` |
| `cat:` | Category | `cat:cs.AI` |
| `co:` | Comment | `co:accepted+NeurIPS` |

Boolean operators: `+` (AND, default), `+OR+`, `+ANDNOT+`, exact phrase
`ti:"chain+of+thought"`, combined `au:hinton+AND+cat:cs.LG`. Base URL:
`https://export.arxiv.org/api/query?search_query=...&sortBy=submittedDate&sortOrder=descending&max_results=10`.

## Semantic Scholar (citations, related papers, authors)

arXiv has no citation data. Semantic Scholar's API is free (about 1 request
per second without a key) and returns JSON, so fetch it with `web_extract`
and read the JSON:

| Need | URL |
|------|-----|
| Paper details + counts | `Arxiv.semanticScholarUrl('paper', '2402.03300')` |
| Who cited it | `Arxiv.semanticScholarUrl('citations', '2402.03300')` |
| What it cites | `Arxiv.semanticScholarUrl('references', '2402.03300')` |
| Keyword search | `https://api.semanticscholar.org/graph/v1/paper/search?query=GRPO+reinforcement+learning&limit=5&fields=title,authors,year,citationCount,externalIds` |
| Author profile | `https://api.semanticscholar.org/graph/v1/author/search?query=Yann+LeCun&fields=name,hIndex,citationCount,paperCount` |

Useful fields: `title`, `authors`, `year`, `abstract`, `citationCount`,
`referenceCount`, `influentialCitationCount`, `isOpenAccess`,
`openAccessPdf`, `fieldsOfStudy`, `publicationVenue`, `externalIds`.

## Procedure

1. **Discover**: `queryUrl` + `web_extract` + `parse`, sorted by date or
   relevance. Done when you have candidate IDs with titles and dates.
2. **Assess impact**: Semantic Scholar paper details for citation counts.
3. **Read the abstract**: `web_extract` on `https://arxiv.org/abs/<id>`.
4. **Read the full paper** only for the few that matter:
   `https://arxiv.org/pdf/<id>` (or `https://arxiv.org/html/<id>` when
   available — cleaner text).
5. **Related work**: Semantic Scholar references/citations.
6. **Cite**: register every paper URL in the `grounded-citations` ledger;
   export BibTeX with `Arxiv.bibtex` when the user wants a `.bib` file
   (`write_file` to `/chat/references.bib`).

## Common Categories

| Category | Field |
|----------|-------|
| `cs.AI` | Artificial Intelligence |
| `cs.CL` | Computation and Language (NLP) |
| `cs.CV` | Computer Vision |
| `cs.LG` | Machine Learning |
| `cs.CR` | Cryptography and Security |
| `stat.ML` | Machine Learning (Statistics) |
| `math.OC` | Optimization and Control |
| `physics.comp-ph` | Computational Physics |

Full list: https://arxiv.org/category_taxonomy

## Pitfalls

- **Rate limits.** arXiv allows about one request every 3 seconds; do not fire
  parallel searches at it. Semantic Scholar allows about 1 per second.
- **Versions.** `arxiv.org/abs/1706.03762` resolves to the latest version;
  `...v1` is immutable. Cite the version you actually read — a later version
  can change substantially. `parse` returns `id` and `version` separately.
- **Withdrawn papers.** The summary carries a withdrawal notice;
  `parse` sets `withdrawn: true` when it sees "withdrawn" or "retracted".
  Check before treating a result as a valid paper.
- **Old-style IDs** (`hep-th/0601001`) are valid; keep the slash.

## Verification

- [ ] Every paper you mention came from a fetched result, with its ID.
- [ ] Versions are stated when the content matters.
- [ ] Paper URLs are registered in the citation ledger when the answer cites them.
