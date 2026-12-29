---
name: codex
description: "Use when driving OpenAI Codex CLI on the user's PC."
version: 1.0.1
author: Hermes Agent, adapted for UnboundChat
license: MIT
metadata:
  hermes:
    tags: [Coding-Agent, Codex, OpenAI, Code-Review, Refactoring]
    related_skills: [claude-code, opencode, requesting-code-review]
    requires_tools: [terminal]
  unboundchat:
    source: "hermes-agent@6f7a7991 skills/autonomous-ai-agents/codex"
---

# Codex CLI

Delegate coding tasks to [Codex](https://github.com/openai/codex) running on the user's PC, driven from the chat through `terminal`. Codex is OpenAI's autonomous coding agent CLI.

## Where this runs

This skill needs a computer the user connected over SSH and granted to this
chat (Settings → Chat → SSH Targets, then allow the target in the chat). Every
command runs on that PC through `terminal`; use `background=true` and
`process` for anything that takes more than a minute, and poll instead of
waiting. The file tools (`read_file`, `search_files`, `patch`, `write_file`)
work on the app's own files (`/chat`, `/project`, `/home`), not on the PC: for
code on the PC read with `terminal` (`rg -n`, `sed -n '1,120p' <file>`,
`git diff`) and change files with a heredoc or `git apply` of a unified diff.
Depending on the chat's permission mode, commands that change the PC may wait
for the user's approval — say what you are about to run and why.

## When to use

- Building features
- Refactoring
- PR reviews
- Batch issue fixing

Requires the codex CLI and a git repository.

## Prerequisites

- Codex installed: `npm install -g @openai/codex`
- OpenAI auth configured: either `OPENAI_API_KEY` or Codex OAuth credentials
  from the Codex CLI login flow
- **Must run inside a git repository** — Codex refuses to run outside one
- Use `pty=true` in terminal calls — Codex is an interactive terminal app

A valid Codex CLI OAuth session (ChatGPT sign-in) lives under
`~/.codex/auth.json` on the PC; do not treat a missing `OPENAI_API_KEY` alone
as proof that Codex auth is missing. Check with
`terminal(command="codex login status")`. If the user must sign in, they do it
on the PC — never ask for their password or key in the chat.

## One-Shot Tasks

```
terminal(command="codex exec 'Add dark mode toggle to settings'", workdir="~/project", pty=true)
```

For scratch work (Codex needs a git repo):
```
terminal(command="cd $(mktemp -d) && git init && codex exec 'Build a snake game in Python'", pty=true)
```

## Background Mode (Long Tasks)

```
# Start in background with PTY
terminal(command="codex exec --sandbox workspace-write 'Refactor the auth module'", workdir="~/project", background=true, pty=true)
# Returns session_id

# Monitor progress
process(action="poll", session_id="<id>")
process(action="log", session_id="<id>")

# Send input if Codex asks a question
process(action="submit", session_id="<id>", data="yes")

# Kill if needed
process(action="kill", session_id="<id>")
```

## Key Flags

| Flag | Effect |
|------|--------|
| `exec "prompt"` | One-shot execution, exits when done |
| `--sandbox workspace-write` (`-s`) | Sandboxed but auto-approves file changes in the workspace (the recommended auto-build mode) |
| `--dangerously-bypass-approvals-and-sandbox` | No sandbox, no approvals (fastest, most dangerous; `--yolo` still works as a hidden alias) |
| `--sandbox danger-full-access` | No Codex sandbox; useful when the host service context breaks bubblewrap |

> **Deprecated:** `--full-auto` still works but the live CLI warns to use `--sandbox workspace-write` instead.

## Sandbox Caveat over SSH

When invoking the Codex CLI from a non-interactive SSH session, Codex
`workspace-write` sandboxing may fail even when the same command works in the
user's interactive shell. A typical symptom is
bubblewrap/user-namespace errors such as `setting up uid map: Permission denied`
or `loopback: Failed RTM_NEWADDR: Operation not permitted`.

In that context, ask the user before falling back to:

```
codex exec --sandbox danger-full-access "<task>"
```

Use process boundaries as the safety layer instead: explicit `workdir`, clean git
status before launch, narrow task prompts, `git diff` review, targeted tests, and
human/agent confirmation before committing broad changes.

## PR Reviews

Clone to a temp directory for safe review:

```
terminal(command="REVIEW=$(mktemp -d) && git clone https://github.com/user/repo.git $REVIEW && cd $REVIEW && gh pr checkout 42 && codex review --base origin/main", pty=true)
```

## Parallel Issue Fixing with Worktrees

```
# Create worktrees
terminal(command="git worktree add -b fix/issue-78 ~/worktrees/issue-78 main", workdir="~/project")
terminal(command="git worktree add -b fix/issue-99 ~/worktrees/issue-99 main", workdir="~/project")

# Launch Codex in each
terminal(command="codex --sandbox workspace-write exec 'Fix issue #78: <description>. Commit when done.'", workdir="~/worktrees/issue-78", background=true, pty=true)
terminal(command="codex --sandbox workspace-write exec 'Fix issue #99: <description>. Commit when done.'", workdir="~/worktrees/issue-99", background=true, pty=true)

# Monitor
process(action="list")

# After completion, push and create PRs
terminal(command="cd ~/worktrees/issue-78 && git push -u origin fix/issue-78")
terminal(command="gh pr create --repo user/repo --head fix/issue-78 --title 'fix: ...' --body '...'")

# Cleanup
terminal(command="git worktree remove ~/worktrees/issue-78", workdir="~/project")
```

## Batch PR Reviews

```
# Fetch all PR refs
terminal(command="git fetch origin '+refs/pull/*/head:refs/remotes/origin/pr/*'", workdir="~/project")

# Review multiple PRs in parallel
terminal(command="codex exec 'Review PR #86. git diff origin/main...origin/pr/86'", workdir="~/project", background=true, pty=true)
terminal(command="codex exec 'Review PR #87. git diff origin/main...origin/pr/87'", workdir="~/project", background=true, pty=true)

# Post results
terminal(command="gh pr comment 86 --body '<review>'", workdir="~/project")
```

## Driving it from the phone

- Confirm the repository path and branch on the PC first; work on a new branch
  or worktree, never directly on the default branch.
- Prefer the one-shot, non-interactive mode. Start it with `background=true`,
  then check on it with `process` every few minutes instead of blocking the
  chat. If your `terminal` tool has no `pty` parameter, use only the
  non-interactive modes (interactive TUIs need `tmux` on the PC).
- Relay short progress to the user (what is done, what is next), not raw logs.
- When the coding agent stops to ask for a permission or a decision, put the
  question to the user with `clarify`; never approve destructive actions
  (deleting files, force-pushing, dropping data) on the user's behalf.
- When it finishes: show `git diff --stat`, run the tests, summarise, and load
  `requesting-code-review` for anything non-trivial. Push or open a PR only
  when the user asked for it.
- Work keeps running on the PC if the app closes or the connection drops;
  reconnect with `process(action="list")` before starting anything new.

## Rules

1. **Always use `pty=true`** — Codex is an interactive terminal app and hangs without a PTY
2. **Git repo required** — Codex won't run outside a git directory. Use `mktemp -d && git init` for scratch
3. **Use `exec` for one-shots** — `codex exec "prompt"` runs and exits cleanly
4. **`--sandbox workspace-write` for building** — auto-approves changes within the sandbox (`--full-auto` is deprecated for this)
5. **Background for long tasks** — use `background=true` and monitor with `process` tool
6. **Don't interfere** — monitor with `poll`/`log`, be patient with long-running tasks
7. **Parallel is fine** — run multiple Codex processes at once for batch work
