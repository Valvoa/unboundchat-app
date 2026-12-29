---
name: docx
description: "Use when reading, writing or revising Word .docx files."
version: 1.1.0
author: Nous Research, adapted for UnboundChat
license: MIT
metadata:
  hermes:
    tags: [word, docx, documents, office]
    category: productivity
    related_skills: [writing, pdf, xlsx, powerpoint, grounded-citations]
  unboundchat:
    source: "hermes-agent@6f7a7991 skills/productivity/docx"
---

# Docx Skill

Read Word documents, write new `.docx` files, and revise documents in an
attached project. The device has no Word library: `read_file` extracts the
text, the Word document tool generates a new file from plain text, and the
project document tools rewrite selected sections of a project document. Rich
layout (styles, images, tracked changes, comments) is not generated — say so
when the user expects it.

## When to Use

- The user asks for a report, letter, memo or contract as a Word file.
- You need the text or outline of a `.docx` someone attached.
- A document in the attached project needs a section rewritten.
- Not for: legacy `.doc` (ask for `.docx` or PDF), or pixel-perfect layout.

## Prerequisites

- `read_file` on a `.docx` returns its text, including table text.
- The Word document tool in your tool list creates a new `.docx` from plain
  text.
- For documents in `/project`, the project document tools (an outline tool
  that returns section selectors plus a revision, and a tool that rewrites
  one section given the expected revision), when present in your tool list.

## How to Run

```
read_file(path="/chat/attachments/contract.docx")
write_file(path="/chat/drafts/letter.md", content="...")   # source of truth
<Word document tool>(file_name="letter.docx", content="<plain text>")
```

## Quick Reference

| Task | How |
|---|---|
| Read text | `read_file` |
| New document | draft in `/chat/drafts/<name>.md`, then the Word document tool |
| Change one section of a project document | outline tool → rewrite-section tool with the expected revision |
| Fill a template | `read_file` the template, replace `{{tokens}}` in `execute_code`, write a new file |
| Compare two versions | `read_file` both, diff in `execute_code` |
| PDF instead | load the `pdf` skill |

## Procedure

1. **Draft as text first.** Write the content to `/chat/drafts/<name>.md`
   with `write_file`. It is the file you revise, cite against, and
   regenerate from. Done when the user agreed on content (for long pieces,
   show the outline first).
2. **Structure for plain text.** Headings on their own line, blank lines
   between paragraphs, simple `-` bullets, tables as aligned rows. Keep
   citation markers `[n]` and a final Sources section when the
   `grounded-citations` ledger is in use.
3. **Generate.** Call the Word document tool with the text and a
   descriptive file name. Done when the tool returns a file.
4. **Revise project documents in place** only through the project document
   tools: read the outline, rewrite the one section that changes, pass the
   revision you read so a concurrent edit is detected instead of
   overwritten. Never regenerate a user's whole document to change one part.
5. **Report limits.** Tell the user which formatting did not carry over
   (styles, fonts, images, headers/footers, tracked changes, comments,
   table of contents fields).

## Pitfalls

- **Tokens split across formatting.** Template tokens that look intact in
  extracted text may be split inside the file; only the extracted text is
  editable here, so a template round-trip produces a plain document.
- **Tracked changes and comments** are not reported separately by text
  extraction; if the user needs them reviewed, ask them to accept/reject in
  Word or export a PDF with markup.
- **Overwriting originals.** Always write a new file name for derived
  documents.
- **Length.** Very long documents can exceed the tool's content limit; split
  into parts or deliver PDF/Markdown alongside.

## Verification

- [ ] `read_file` on the generated `.docx` returns the intended text in order.
- [ ] Project edits went through the section tool with the revision you read.
- [ ] The user was told what formatting is not reproduced.
