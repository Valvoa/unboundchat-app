---
name: skill-authoring
description: "Use when creating, patching or restructuring a skill."
version: 2.0.0
author: Hermes Agent, adapted for UnboundChat
license: MIT
metadata:
  hermes:
    tags: [skills, authoring, conventions, skill-md, learning]
    related_skills: [unboundchat-agent]
  unboundchat:
    source: "hermes-agent@6f7a7991 skills/software-development/hermes-agent-skill-authoring"
---

# Skill Authoring

Skills are your procedural memory: the instructions for doing a class of task
the most efficient and correct way, to THIS user's specifications. You write
and improve them with `skill_manage`; the next session starts already knowing.
This skill is the format and the judgement for doing that well — it applies
to live edits the user asks for and to the background review after a session.

## When to Use

- The user corrects your style, format or workflow ("stop doing X", "always
  Y", "that's too long") — encode it in the skill that governs that task.
- A non-trivial technique, workaround or tool-usage pattern worked and will
  recur.
- A skill you loaded turned out wrong, incomplete or outdated.
- The user asks to create, edit, merge or clean up skills, or runs `/learn`.
- Don't use for: facts about the user or their environment that apply to
  every session (those go to `memory`), or one-off task narratives.

## Prerequisites

`skills_list`, `skill_view` and `skill_manage` in your tool list. A new skill
appears in the skills index from the next session; in the current session
load it with `skill_view` if you need it again.

## How to Run

`skill_manage` takes an ordered `operations` array and applies it atomically:
any failure rolls every touched skill back.

```
skill_view(name="web-research")                         # always read first
skill_manage(operations=[
  {"name": "web-research", "action": "patch",
   "old_string": "- Max 3 ids per sentence.",
   "new_string": "- Max 3 ids per sentence.\n- Lead with the answer; the user reads on a phone."}
])
```

## Quick Reference

| Action | Shape | Use for |
|---|---|---|
| `patch` | `name, old_string, new_string[, replace_all, file_path]` | targeted fixes — the default |
| `patch` (rewrite) | `name, content` | whole-file rewrite; last resort, read it first |
| `create` | `name, content[, category]` | a new class-level skill; must precede its other ops |
| `write_file` | `name, file_path, file_content` | add or replace `references/`, `templates/`, `scripts/`, `assets/` files |
| `remove_file` | `name, file_path` | delete a support file |
| `delete` | `name[, absorbed_into]` | remove a skill; must be the only op in the call |

## Procedure

1. **Pick the target, in this order** — take the earliest that fits:
   1. **Patch a skill that was loaded this session** and covers the lesson.
   2. **Patch an existing umbrella skill** found with `skills_list` +
      `skill_view`: add a step, a pitfall, or broaden its trigger.
   3. **Add a support file** under an existing umbrella (see step 4).
   4. **Create a new class-level skill** only when nothing covers the class.
   Done when you can name the one skill that owns the lesson.
2. **Read before write.** `skill_view(name)` before patching SKILL.md, and
   `skill_view(name, file_path=...)` before overwriting or removing a support
   file. `skill_manage` refuses edits to a target you have not read (or that
   changed since you read it).
3. **Write the lesson, not the log:**
   - Procedure first: steps in the order they are done, with the concrete
     tool calls and decision points; pitfalls attach to the step they affect.
   - A pitfall is a generalizable rule plus one clause of why, imperative:
     "Fetch the page with `web_extract` before citing it — a search snippet
     supports only what it literally says."
   - No dates, ticket numbers, or quoted user text as content; the rule must
     stand without the incident behind it.
   - The same lesson twice is ONE rule: search the skill and its
     `references/` first and strengthen the existing sentence.
   - Fix in place: edit the sentence that misled; never append "UPDATE:
     actually…".
   - Don't restate what tool descriptions or the system prompt already say.
   Done when every added line changes behaviour.
4. **Choose the right file.** Always-on rules and standing user preferences
   live in SKILL.md, whole. Support files are for depth needed sometimes:
   - `references/<topic>.md` — a decision table, recipe, provider quirks.
     Name by topic, extend before adding; never `<date>-<incident>.md`.
   - `templates/<name>.<ext>` — starter files to copy and modify.
   - `scripts/<name>.js` — deterministic helpers for `execute_code`: plain
     JavaScript, no `require`/`import`, no network, one global object, output
     via `console.log`. The agent loads them with
     `skill_view(name, file_path='scripts/x.js')` and passes the source to
     `execute_code`.
   - `assets/` — other static files the skill hands out.
   Give SKILL.md a one-line pointer to every support file.
5. **Name and describe it (new skills).** Name: lowercase letters, digits,
   `-` or `_`, at most 64 characters, at the CLASS level (`invoice-processing`,
   not `fix-march-invoice`). Description: at most 60 characters, one sentence
   starting "Use when …" and ending with a period; the index shows only the
   first 57 characters, so the trigger must fit there. Quote it if it
   contains a colon.
6. **Structure (new skills).** Frontmatter, then:

   ```
   ---
   name: invoice-processing
   description: "Use when extracting and filing invoice data."
   version: 0.1.0
   license: MIT
   metadata:
     hermes:
       tags: [Invoices, Finance]
       related_skills: [pdf, xlsx]
   ---

   # Invoice Processing

   Two or three sentences: what it does, what it doesn't.

   ## When to Use          — triggers, plus "Don't use for:"
   ## Prerequisites        — connected accounts, tools that must be present
   ## How to Run           — the canonical tool calls
   ## Procedure            — numbered steps, each ending in a checkable "Done when"
   ## Pitfalls             — rule + why
   ## Verification         — how to prove it worked
   ```

   Target ~100 lines for a simple skill, ~200 for a complex one; move bulk
   into `references/`. A skill that needs the PC's terminal declares
   `requires_tools: [terminal]` under `metadata.hermes` so it only appears
   when a computer is connected.

## Do not capture

These harden into self-imposed constraints that bite later:

- Environment failures the user can fix (account not connected, missing
  permission, app setting off). Capture the fix under a setup section, never
  "this doesn't work".
- Negative claims about tools ("the browser can't do X", "execute_code can't
  call Y"); they outlive the bug that caused them.
- Transient errors that resolved; if a retry worked, the lesson is the retry.
- One-off task narratives ("summarize today's news" is not a class of work).
- Unresolved failures dressed up as a method. If nothing worked, save nothing.

## Pitfalls

- **Protected skills.** Bundled skills, imported skills, pinned skills and
  skills the user wrote are theirs: the background review must not change
  them. In the foreground, edit a user's skill only when they asked.
- **Router skills.** A skill whose body is mostly "load skill X for Y" adds a
  hop and duplicates the siblings' triggers. Don't write it.
- **Narrow siblings.** Prefer extending an umbrella over a new skill for one
  variant; a library of one-session skills is the failure shape.
- **Secrets.** Never write keys, passwords, tokens or personal data into a
  skill; skills sync across the user's devices and can be exported.
- **`related_skills`** must name skills that exist (`skills_list`).
- **Whole-file rewrites** drop other people's lines; patch instead.

## Verification

- [ ] The lesson lives in exactly one skill, stated once, as a rule with a why.
- [ ] Name, description (≤60 chars, "Use when …") and frontmatter are valid.
- [ ] Every support file is pointed to from SKILL.md.
- [ ] No protected skill was modified without the user asking.
- [ ] The receipt you give the user names the skill and the change in one line.
