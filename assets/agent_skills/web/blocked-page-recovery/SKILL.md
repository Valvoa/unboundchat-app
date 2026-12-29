---
name: blocked-page-recovery
description: "Use when a fetch fails: 403/429, paywall, WAF, bot wall."
version: 1.0.0
author: Hermes Agent, adapted for UnboundChat
license: MIT
metadata:
  hermes:
    tags: [Research, Archives, Wayback, Paywall, WAF, Fallback]
    related_skills: [grounded-citations]
  unboundchat:
    source: "hermes-agent@6f7a7991 skills/web/blocked-page-recovery"
---

# Blocked-Page Recovery

When a page won't fetch — 403/429, Cloudflare "Just a moment...", a paywall,
or a bot-detection interstitial — don't give up and don't loop on the same
URL. Third-party services often hold a **copy** of the page. Work down this
ladder, cheapest first.

## The ladder

```
1. Wayback Machine  — archive.org "available" API  (snapshot + timestamp)
2. archive.today    — domain rotation: archive.ph → .md → .li → .is
3. API-first pivot  — look for /api/, .json, RSS or a sitemap on the same host
4. Real browser     — browser_navigate as the last, most expensive resort
```

Every rung is fetched with `web_extract` (or `browser_navigate` for rung 4).
`scripts/recover.js` supplies the candidate URLs and rejects fake successes;
load it with `skill_view(name='blocked-page-recovery',
file_path='scripts/recover.js')` and put its source at the top of an
`execute_code` call:

```js
// <contents of scripts/recover.js>
const target = 'https://example.com/blocked-article';
for (const step of Recover.ladder(target)) {
  if (step.route === 'browser') break;          // leave the browser to the caller
  const res = await tools.web_extract({urls: [step.url]});
  const page = (res.results || [])[0] || {};
  const body = page.content || '';
  if (step.route === 'wayback_discovery') {
    const snap = Recover.parseWaybackAvailable(body);
    if (!snap) continue;
    const s = await tools.web_extract({urls: [snap.url]});
    const text = ((s.results || [])[0] || {}).content || '';
    if (!Recover.validate(text, 'wayback', target, {format: 'text'})) {
      console.log(JSON.stringify({route: 'wayback', url: snap.url,
          snapshot: snap.timestamp, provenance: 'snapshot'}));
      console.log(text.slice(0, 4000));
      break;
    }
    continue;
  }
  const why = Recover.validate(body, step.route, target,
      {format: 'text', title: page.title});
  console.log(step.route, why || 'OK');
  if (!why) { console.log(body.slice(0, 4000)); break; }
}
```

The result shape of `web_extract` may differ; print one raw result first if
the fields are not `results[].content` / `title`.

## Provenance discipline (non-negotiable)

Every recovered copy carries a provenance you MUST preserve when citing:

| Route | Provenance | How to cite |
|-------|-----------|-------------|
| Wayback / archive.today | `snapshot` | Cite WITH the snapshot date: "as archived 2026-08-06". Never present a snapshot as the live page — it may be stale. |
| Live fetch / API pivot / browser | `live` | Cite normally. |

If the user needs *current* data (prices, availability, breaking news), a
snapshot is context, not an answer — say so explicitly and note its age.
Register the snapshot URL (not the original) in the `grounded-citations`
ledger so the link the reader clicks is the copy you actually read.

## Manual routes

### 1. Wayback Machine (best provenance, try first)

`web_extract` on `https://archive.org/wayback/available?url={URL}` returns
the closest snapshot URL and timestamp as JSON; fetch
`archived_snapshots.closest.url`. To enumerate many snapshots (or recover a
deleted page), use the CDX index
`https://web.archive.org/cdx/search/cdx?url={URL}&output=json&limit=10`.

CDX intermittently returns 503 under load — if it does, fall back to the
`available` API; don't retry-hammer it. The redirect form
`https://web.archive.org/web/2/{URL}` jumps to the newest snapshot when the
discovery API is rate-limited.

Works for: any publicly crawled URL. Fails for: robots-blocked sites,
never-crawled URLs, JS-only SPAs (snapshots don't render).

### 2. archive.today (paywalls, deleted content)

User-submitted archives — often has paywalled news articles Wayback lacks.
Rate-limits aggressively (429) and rotates domains, so try
`https://archive.ph/newest/{URL}`, then `.md`, `.li`, `.is`.

**Validate the body, not the status code** — a 429 still ships several KB of
rate-limit HTML that looks like a success to a size check alone.

### 3. API-first pivot

WAFs protect the HTML surface far more aggressively than the data endpoints
behind it. After 2-3 blocked attempts on a site, stop fighting the HTML and
look for:

- `/api/...`, `/graphql`, or `.json` variants of the page URL
- An RSS/Atom feed (`/feed`, `/rss`, `<link rel="alternate">` in any copy
  you did recover)
- A sitemap (`/sitemap.xml`) revealing canonical URLs that may not be gated

### 4. Real browser

`browser_navigate` can render JavaScript pages when the reported platform
capability supports it. It does not promise to pass bot checks or access walls. If the page needs a login or a CAPTCHA, ask the user to take
over the browser; never type their password, card number or one-time code
yourself. Read the result with `browser_snapshot`.

## Fake successes — routes that LIE

These return HTTP 200 with a plausible body that is NOT the page. `validate`
rejects them; reject them manually too:

- **Google Cache is dead** (since mid-2024). `webcache.googleusercontent.com`
  returns a Google Search interstitial with a JS redirect, not a cache. Never
  use it.
- **AMP caches** (`*.cdn.ampproject.org`) mostly return a ~300-byte
  `<title>Redirecting</title>` meta-refresh stub pointing back at the
  original (blocked) URL. Treating that as success creates a fetch loop.
- **Rate-limit bodies**: archive.today 429 pages are multi-KB. Check for the
  target's actual content (title words, expected strings), not just size.

Detection heuristics in `validate`: body under a per-route byte floor (lower
floors with `format: 'text'`, because `web_extract` returns cleaned markdown);
meta-refresh/JS-redirect stubs whose target is the original host; interstitial
titles ("Just a moment", "Redirecting", "Google Search", "Attention
Required").

## Proxy relays: don't

Generic "web proxy" relays are man-in-the-middle by construction. Never send
cookies or credentials through one, and don't use them for anything the user
will rely on — provenance is unverifiable. Prefer archives, which at least
timestamp their copies.

## Pitfalls

- Looping on the original URL after it failed twice — move down the ladder.
- Citing a snapshot without its date.
- Trusting a 200 status or a large body without `validate`.
- Repeating a blocked browser request instead of using a permitted public
  alternative or reporting the access limit.

## Verification

- [ ] The recovered text contains the expected title or key phrases.
- [ ] `validate` returned `null` for the body you used.
- [ ] Snapshot copies are cited with their timestamp and labelled as archived.
