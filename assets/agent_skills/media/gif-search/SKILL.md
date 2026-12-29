---
name: gif-search
description: "Use when the user wants a GIF or reaction image."
version: 1.1.0
author: Hermes Agent, adapted for UnboundChat
license: MIT
metadata:
  hermes:
    tags: [GIF, Media, Search, Tenor, Giphy]
  unboundchat:
    source: "hermes-agent@6f7a7991 skills/media/gif-search"
---

# GIF Search

Find reaction GIFs and animated images and show them in the chat. The upstream
skill called the Tenor API with an API key; here the in-app browser does the
search, so no key or setup is needed.

## When to Use

- "Find me a GIF of a cat high-fiving", "send a celebration GIF"
- Adding a reaction image to a message or document the user is writing
- Not for: generating a new image (use `image_generate`) or finding stock
  photos with licensing needs (search the stock site and state its license).

## How to Run

```
browser_navigate(url="https://tenor.com/search/thumbs-up-gifs")
browser_get_images()
```

Tenor search URLs are `https://tenor.com/search/<words-joined-by-dashes>-gifs`;
Giphy's are `https://giphy.com/search/<words-joined-by-dashes>`. If the
browser is busy or blocked, `web_search` with `site:tenor.com <query> gif`
finds individual GIF pages to open.

## Procedure

1. **Turn the request into search words.** Two to four concrete words beat a
   sentence ("cat high five", not "a funny cat giving a high five"). Done when
   you have one primary query and one fallback.
2. **Search** with `browser_navigate` on the Tenor search URL.
3. **Collect candidates** with `browser_get_images`. Keep images whose URL
   ends in `.gif` or `.webp` (or points at `media.tenor.com` /
   `media.giphy.com`) and whose alt text matches the request; skip ads,
   avatars and site logos. Done when you have 3–5 candidates.
4. **Check before showing** when the request is specific: `browser_vision`
   on the results page, or `vision_analyze` on a candidate URL, confirms the
   GIF shows what was asked.
5. **Show** the best 1–3 inline with markdown, each with its source page:
   `![cat high five](https://media.tenor.com/.../cat.gif)`. Prefer the
   smaller preview variants (Tenor's `tinygif`-style URLs) on phones.

## Pitfalls

- **Hotlinked URLs expire or change.** If the user wants to keep a GIF, say
  so and link its Tenor/Giphy page, which is stable.
- **Content filters.** Search results are not safety-filtered for every
  audience; skim the candidates before posting into a shared context.
- **Copyright.** GIFs are for personal/reaction use; don't present them as
  licensed assets for commercial work.

## Verification

- [ ] Every shown GIF came from the search results in this run.
- [ ] The first choice matches the request (checked visually when it mattered).
- [ ] Each GIF has its source page link.
