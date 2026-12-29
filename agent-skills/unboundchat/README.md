# Publishing the UnboundChat Hermes skill

This is an instruction-only stock Hermes skill. It adds no daemon, plugin,
Hermes patch, background job, or dependency. It also works without Unbound
Connector for the family, health and update tasks.

The official connector install command is:

```sh
curl -fsSL https://unboundchat.net/connector/install.sh | sh -s -- --user
```

The installer checks an Ed25519-signed manifest with its pinned public key,
then the version and binary checksum. The release owner must publish the signed
release and deploy the hosting route before distributing this skill.
Confirm the release can render its real pairing QR in a server terminal.
The source tests do not prove a live enrollment, update, rollback or pairing.

Publish this directory unchanged in the public `Valvoa/unboundchat-app` repo.
Once that revision is public, users can install from Hermes chat:

```text
/skills install Valvoa/unboundchat-app/agent-skills/unboundchat
```

Or use the direct file URL (replace `<published-ref>` with a public commit
or tag; do not paste the placeholder):

```text
/skills install https://raw.githubusercontent.com/Valvoa/unboundchat-app/<published-ref>/agent-skills/unboundchat/SKILL.md
```

The shell equivalent is `hermes skills install <identifier-or-url>`.
No registry listing is required for a direct repo/path or HTTP(S) file URL.
A bare `unboundchat` name needs a searchable, unambiguous hub entry; publishing
the repo alone does not create one. Let Hermes scan the skill. Review findings;
do not force installation past a dangerous verdict.

## Checked stock format

Source: the read-only Hermes checkout supplied for this task. Relevant files:

- `hermes_cli/skills_hub.py`: `_read_frontmatter`, name checks, `do_publish`.
- `tools/skills_hub_models.py`: `_parse_frontmatter`, safe bundle paths.
- `tools/skills_hub_sources.py`: `UrlSource` and its name resolution.
- `tools/skills_guard.py`: structural size limits and executable checks.
- `tests/tools/test_skills_hub.py`, `tests/tools/test_skills_guard.py` and
  `website/docs/user-guide/features/skills.md`: examples and boundary cases.
- `hermes_cli/profile_cmd.py`, `hermes_cli/gateway_enroll.py`, subcommand
  parsers and `website/docs/getting-started/updating.md`: stock operations.

Layout: `unboundchat/SKILL.md`, with YAML frontmatter starting at byte zero
and a closing `---` line. Supply nonempty string `name` and `description`.
Stock publishing requires description; stock installs can infer a missing
name, but this package deliberately supplies both. Optional metadata is not
needed. Names match `^[a-z][a-z0-9_-]*$` after trimming/lowercasing; `skill`,
`readme`, `index` and `unnamed-skill` are reserved. These code paths impose no
64-character name or 1024-character description limit.

Stock scanner limits: 50 files, 256 KiB per file, 5120 KiB total. These are
scan thresholds, not all hard install limits (the total-size finding is only
informational). Our test keeps this package within all three. Optional support
folders are `references/`, `templates/`, `scripts/`, `assets/`, `examples/`.
Direct URLs fetch explicitly referenced support files. Scripts are allowed;
the scanner recognizes executable `.sh`, `.bash`, `.py`, `.rb`, `.pl` files.
Scripts are not run at install time. This skill ships none.

## Local validation

Bun is already used for the connector. This docs-only test needs no install
or Flutter build. From the repo root, run the required machine guard, then:

```sh
bun test agent-skills/test/unboundchat.test.ts --max-concurrency=2
```

Set `HERMES_SOURCE_ROOT` and `HERMES_PYTHON` to an existing stock checkout and
interpreter to also compare with its real Python parsers and name checks.
That check reads source and runs extracted functions only; it does not import
the Hermes CLI, write upstream bytecode, install a skill or contact a service.
