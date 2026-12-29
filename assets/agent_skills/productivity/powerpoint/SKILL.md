---
name: powerpoint
description: "Use when reading or building a PowerPoint .pptx deck."
version: 1.0.0
author: Nous Research, adapted for UnboundChat
license: MIT
metadata:
  hermes:
    tags: [powerpoint, pptx, slides, presentations, productivity]
    category: productivity
    related_skills: [docx, xlsx, baoyu-infographic, grounded-citations]
  unboundchat:
    source: "hermes-agent@6f7a7991 skills/productivity/powerpoint"
---

# Powerpoint Skill

Read slide decks and build new ones. `read_file` extracts slide text and
notes from a `.pptx`; the PowerPoint document tool generates a new deck from
a list of slides with a title and body each. Templates, charts, images,
themes and in-place edits of an existing deck are not available on the
device — the value you add is the storyline and the words.

## When to Use

- The user asks for a slide deck, pitch deck or presentation file.
- You need the content of a `.pptx` someone shared.
- Turning a report or document into slides.
- Not for: editing a user's existing deck in place, brand templates, charts
  inside slides, or legacy `.ppt` files.

## Prerequisites

- `read_file` on a `.pptx` returns slide text (and speaker notes when
  present).
- The PowerPoint document tool creates a deck from `slides` =
  `[{title, body}]`.
- `image_generate` can make illustrations the user can place themselves; the
  generated deck does not embed images.

## How to Run

```
read_file(path="/chat/attachments/q3-review.pptx")
<PowerPoint document tool>(file_name="q4-plan.pptx",
    slides=[{title: "Q4 plan", body: "Three priorities\n- ...\n- ..."}, ...])
```

## Procedure

1. **Storyline first.** Write the deck as an outline in the chat or in
   `/chat/drafts/<name>.md`: one sentence per slide stating its point (the
   "headline"), in the order the audience needs them. Get agreement on the
   outline for decks over ~8 slides. Done when every slide has one point.
2. **Title = the point.** Slide titles are full takeaway sentences
   ("Churn fell 18% after the pricing change"), not topic labels ("Churn").
3. **Body = evidence.** 3–5 bullets of at most ~12 words each, numbers with
   units and period. Put detail in the speaker-facing document, not on the
   slide.
4. **Standard spine:** title slide → the answer/summary → supporting slides
   → risks or open questions → next steps/ask → Sources (when the
   `grounded-citations` ledger was used; `style: 'plain'`).
5. **Generate** with the PowerPoint document tool. Done when it returns a
   file.
6. **Report limits:** plain layout, no charts, images or theme; offer the
   outline as text so the user can paste it into their own template.

## Pitfalls

- **URLs in bullets** wreck the layout and cannot be clicked when projected;
  cite with `[n]` and list sources on the last slide.
- **Wall of text.** If a body needs more than five bullets, split the slide.
- **Reading decks:** extracted text loses layout, so a chart slide may read
  as a few axis labels; say when a slide's meaning was in a visual you could
  not see.
- **Editing a user's deck:** do not regenerate it wholesale; propose the
  changed slide text and let them apply it in their template.

## Verification

- [ ] Reading only the slide titles tells the whole story.
- [ ] `read_file` on the generated deck shows every slide in order.
- [ ] Numbers on slides match their sources.
