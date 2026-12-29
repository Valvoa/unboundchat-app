# Contributing

Thank you for looking at the code. This page says how to send a change and which
checks to run. We read what people send, but we do not promise an answer, a date
or that a change will be accepted. For anything large, open an issue first and
describe the idea before you write the code.

Security problems do not belong in issues or pull requests. Follow
[`SECURITY.md`](SECURITY.md) instead.

## Reporting a bug

Look at the [known issues](KNOWN_ISSUES.md) first. If the bug is not there, open
an issue in this repository and write:

- the app version and your system, for example Ubuntu 24.04 or Android 15. If
  the bug is about your own agent, add the output of `unbound-connector version`;
- the steps that lead to the bug;
- what you expected, and what happened instead.

Issues are public. Leave out API keys, passwords, recovery words, chat text and
email addresses, and look through a log or a picture before you attach it.

## License

The project's own code, including protocol/, is published under the MIT
licence in LICENSE. Contributions are accepted under that same MIT licence.
Submit only work you have the right to license this way. No contributor
licence agreement or signature is needed.

Third-party code, assets and fonts keep their own licences and notices, listed
in THIRD_PARTY_NOTICES.md and docs/oss/asset-licenses.md. Respect every
upstream licence: keep copyright and licence notices intact, do not relabel
third-party code as MIT, and name the source and licence of anything you copy
in. Brand use is covered separately in TRADEMARKS.md.

## Making a change

1. Set up the app with the [README quickstart](README.md#quickstart).
2. Make a branch for your change. Keep it small, about one thing.
3. Run the checks below that your change affects.
4. Commit and open a pull request. Describe the bug or goal, what the app does
   after your change, and how you checked it. For a visible change, add
   pictures from before and after.

[`docs/architecture.md`](docs/architecture.md) helps you find the right place in
the code. The code rules are in
[`docs/engineering-standards.md`](docs/engineering-standards.md).

Marks like `chatapp-abc12` in comments are numbers on our internal task board.
They do not open from outside, and you do not need them.

The commit hook in `scripts/hooks/` is optional. If you turn it on, it needs
`dart` and Gitleaks 8.30.1.

Add tests for changed behavior. Preserve semantics, accessibility,
translations, and existing license notices. Do not add secrets, user content
or prompts to logs, fixtures, or bug reports.

Keep translations and generated files in sync when you change their sources.
Generated Dart is committed: after changing an annotated source, run
`dart run build_runner build --delete-conflicting-outputs`. Add new
user-facing strings to every `lib/l10n/app_*.arb` file, then run
`flutter gen-l10n`.

## Checks

The public workflow, `.github/workflows/public-ci.yml`, runs these checks on
GitHub-hosted runners for pushes and pull requests. Run the ones your change
affects locally. The first `flutter pub get` and `bun install` download
packages unless your caches already hold them. The tests below use no
accounts, keys or deployment configuration.

Flutter, from the repository root, with the version in `.flutter-version`:

```sh
flutter pub get
flutter analyze --no-pub
dart format --output=none --set-exit-if-changed lib/ test/
flutter test --no-pub --concurrency=2 test/unit/core test/unit/repositories test/unit/sync
```

Also run the test files for the code you change:
`flutter test --no-pub --concurrency=2 <changed test paths>`.
Some of them run code of the connector and the relay: install Bun and Node, and
run `bun install --frozen-lockfile` in `connector/` and in `relay/` first. Tests
that open a page in Chromium are skipped until you run `npm ci` in
`linux/browser/` and set `UNBOUND_TEST_CHROMIUM` to its path.

The eight browser scenarios in
`test/scenarios/agent/browser_task_scenarios_test.dart` run on Linux and are
skipped until four variables hold absolute paths. Make the two
scripts executable first, with `chmod +x linux/browser/*.sh`.

- `UNBOUND_TEST_NODE`: the Node program
- `UNBOUND_TEST_DRIVER`: `linux/browser/driver.mjs`, after the `npm ci` above
- `UNBOUND_TEST_LAUNCHER`: `linux/browser/launch.sh`
- `UNBOUND_TEST_CHROMIUM`: the program `chrome-headless-shell` of Chromium

They also need permitted user and mount namespaces, which a stock Ubuntu 24.04
restricts, and delegated cgroup v2 memory and pids controls. Details are in
`tool/linux/README_browser_runtime.md`.

Connector, from `connector/`, with Bun 1.3.14 and Node 22:

```sh
bun install --frozen-lockfile
bun run typecheck
bun test --concurrency=2 test/mcp test/openclaw test/core/content.test.ts test/core/chat-title.test.ts
```

Relay push tests, from `relay/`:

```sh
bun install --frozen-lockfile
bun run typecheck
bun run test test/webpush.test.ts
```

Website and admin panel, from `website/` and from `admin/`:

```sh
bun install --frozen-lockfile
bun run typecheck
bun test
```

Supabase functions, from `supabase/functions/`, with Deno 2.9.4:

```sh
deno task check
deno task test
```

Run the named files, not a bare full run. Some app and relay tests need
deployment files or host tools that are not part of this source copy, and the
connector's stock-agent integration tests are not in this public workflow. Say
in the pull request which checks you could not run.

Record the exact commands and results in the pull request. Do not weaken
checks or raise limits to hide a failure.
