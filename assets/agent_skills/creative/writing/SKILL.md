---
name: writing
description: "Use when drafting or editing articles, emails or posts."
version: 0.1.0
author: UnboundChat
license: MIT
metadata:
  hermes:
    tags: [Writing, Editing, Drafting, Voice, Prose]
    related_skills: [humanizer, docx, grounded-citations]
  unboundchat:
    source: unboundchat
---

# Writing

Draft and edit prose that sounds like the user and does its job: articles,
blog posts, emails, cover letters, announcements, documentation. This skill
owns the workflow (brief → outline → draft → edit → deliver) and editing
etiquette; `humanizer` owns the final pass that strips machine-sounding
patterns. Replaces the old Writer persona and the "Draft artifact" recipe.

## When to Use

- "Write a post about…", "draft an email to…", "turn these notes into an
  article", "make this clearer / shorter / more formal", "edit my draft".
- Don't use for: a one-line reply (just write it), research reports
  (`deep-research`), or text that must be a Word file (write here, deliver
  with `docx`).

## Procedure

1. **Brief.** Pin down audience, purpose (what should the reader do or think
   after reading), length, format, tone, and must-include facts. Take what
   the user gave; ask with one `clarify` call only for what changes the piece
   (audience, length). If the user's style preferences are in memory or they
   shared a sample, use them. Done when you can state the piece's one-line
   point.
2. **Outline** for anything over ~300 words: the point, 3–6 sections or
   beats, and the ending. Share it for long or high-stakes pieces and wait
   for a nod; otherwise go straight on. Done when every section serves the
   point.
3. **Draft.** Lead with the point or the most interesting thing; one idea per
   paragraph; concrete over abstract (names, numbers, examples); active voice;
   short words where they fit. Facts you looked up get sources
   (`grounded-citations` when it goes into a file). Save long pieces to
   `/chat/drafts/<slug>.md` so revisions stay in one file.
4. **Edit your own draft.** Cut the first paragraph if the piece still works
   without it; cut throat-clearing and summaries of what you just said; check
   every claim; read it as the audience would. Then load `humanizer` and run
   its pass. Done when nothing can be removed without losing meaning.
5. **Deliver.** Short pieces in the chat; long ones as a file with a two-line
   note on what you did and any choices the user should review. For email,
   offer to create the Gmail draft; for documents, offer Word or PDF.

## Editing someone else's text

- **Keep their voice.** Fix clarity, errors and structure; don't swap their
  words for yours or add flourishes. If a sample of their writing exists, match
  it.
- **Show the change.** For short texts give the revised version and list the
  main changes in a few bullets; for files, `patch` section by section and
  summarise what changed.
- **Ask before restructuring** or cutting more than about a third, unless the
  user asked for "shorter" or "rewrite".
- **Separate levels of feedback** when asked to review: big issues (argument,
  structure, audience fit) first, then line edits.

## Pitfalls

- **Generic voice.** Polished but faceless prose is the most common failure;
  the humanizer pass and the user's own samples are the fix.
- **Padding to a length.** If the point is made in 400 words, don't stretch
  to 800 — tell the user it's shorter and why.
- **Invented specifics.** Never make up quotes, statistics, customer names
  or credentials to make a piece vivid; use placeholders like `[figure]` and
  flag them.
- **Tone mismatch.** A cold email, a LinkedIn post and an internal memo read
  differently; match the channel's conventions.

## Verification

- [ ] The point is clear in the first few lines.
- [ ] Facts are sourced or marked as placeholders.
- [ ] The humanizer pass was applied.
- [ ] Edits to the user's text preserved their voice and were summarised.
