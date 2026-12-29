<p align="center">
  <img src="docs/images/banner.png" alt="UnboundChat: every AI you use, in one open app" width="860">
</p>

<p align="center">
  <a href="https://play.google.com/store/apps/details?id=com.marko.unboundchat">Google Play</a> ·
  <a href="https://apps.microsoft.com/detail/9n9173g2d9f7">Microsoft Store</a> ·
  <a href="https://unboundchat.net/#download">Linux and APK</a> ·
  <a href="https://unboundchat.net">unboundchat.net</a>
</p>

# UnboundChat

People reach AI in different ways: a cloud model with an API key, a model on
their own machine, or an agent such as Hermes or OpenClaw on their own server.
Each way usually comes with its own app, and you rarely see where your words go.

UnboundChat brings these ways into one app. Your chats, files and agents are in
one place, on your phone and on your computer. The source is open, so you do not
have to take our word for what happens to your data.

<p align="center">
  <img src="docs/images/models.png" alt="Choosing a model or an agent from one list" width="24%">
  <img src="docs/images/agent-chat.png" alt="A chat with your own agent" width="24%">
  <img src="docs/images/research.png" alt="An answer with sources you can check" width="24%">
  <img src="docs/images/files-voice.png" alt="Files, images and voice in one chat" width="24%">
</p>

## Pick how you connect, and see who can read it

You can use one way or several, side by side.

| Way | What you need | Where your messages go |
| --- | --- | --- |
| **Cloud models** | Your key for OpenRouter, OpenAI or Google Gemini | Straight from your device to that provider |
| **Your own models** | The address of Ollama, llama.cpp, vLLM, LM Studio or another OpenAI-compatible server | Straight from your device to your server |
| **Your own agent, Encrypted mode** | Hermes or OpenClaw, with the Unbound Connector beside it | To your server, end-to-end encrypted. Our relay passes them on and cannot read them |
| **Your own agent, Simple mode** | Hermes and a free UnboundChat account, nothing to install | Through our server, which can technically read them. The app marks this mode |
| **Free messages** | Nothing. Only in the apps we publish, while you have no OpenRouter key and no agent of your own | Through our server to a model provider, because we pay for them |

The company that runs a model, and the agent you connect, still read what you
send them. No app can change that. Tools such as web search, voice, diagrams or
Google Drive send what they need to those services when you use them.

## Nothing taken behind your back

- **Your chats live on your device**, in an encrypted database. You need no
  account to chat.
- **Your keys stay yours.** API keys are in your system's protected storage. If
  you turn on sync, copies are encrypted on your device before they are uploaded.
- **Sync is optional**, and chats are encrypted before they leave the device.
- **Reports are off until you say yes.** They carry error codes, counts and a random
  number for the installation. We do not put your messages in them. Counts go to
  Supabase, crash reports to Sentry.
  The switch is in Settings → About → Help Improve UnboundChat.
- **You can check all of this.** The app, the connector, the relay and the server
  code are in this repository, and you can build the app yourself.

We also write down what is not good enough yet. Today two things matter most here:
[cost records are synced without encryption](KNOWN_ISSUES.md#usage-cost-records-are-synced-without-encryption),
and accounts with a 12-word phrase have
[a weakness on the sign-in server](KNOWN_ISSUES.md#with-a-12-word-account-the-sign-in-server-could-work-out-the-key).
Attached files are ordinary files in the app's folder, not encrypted by the app.

## What you can do with it

- **Chat** with many models: text, images, files, voice, web search and generated
  images.
- **Run your own agent from your phone.** See what Hermes or OpenClaw is doing and
  approve what it wants to run. With Hermes you can answer its questions too. No
  server yet? The app can set one up with Hermes on your own Hetzner or
  DigitalOcean account.
- **Use the agent inside the app** for research, documents, tables and a browser,
  and with Google Drive, Gmail, Calendar and Contacts. You decide what it may do
  on its own and what it has to ask about.
- **Keep order** with folders, projects, search, prompts, personas and memories.
- **Take your data with you:** export to JSON, Markdown, plain text or PDF, and
  password-encrypted backups.
- **Use your language.** The app is translated into 31 locales.

You can install it on Android, Windows and Linux. The code for iOS and macOS is
here too, but we have not published those apps.

## Where we are going

We want UnboundChat to be the one dependable place for people who use AI in every
way there is: any model, any agent, any platform. When a new way matters to people,
we want to support it, and to say plainly who can read your messages on that way.
Reliability comes before new features.

## Take part

The source is open now, and you can help make UnboundChat better.

- **Something is broken?** Look at the [known issues](KNOWN_ISSUES.md), then
  [report the bug](CONTRIBUTING.md#reporting-a-bug).
- **A model, an agent or a feature is missing?** Open an issue and tell us how you
  use it.
- **You want to change the code?** Start with the [quickstart](#quickstart), which
  needs no keys and no account, and read [`CONTRIBUTING.md`](CONTRIBUTING.md). The
  maintainer reads and approves every change before it goes in.
- **Found a security problem?** Do not open a public issue. Follow
  [`SECURITY.md`](SECURITY.md).

## What is open and what is not

Open, under the MIT licence: the app, the Unbound Connector, the relay, the
protocol, the sync database and its server functions.

The code for billing, subscriptions and server limits is included too.

Not in this copy: our deployment settings and keys, signing material,
production data, our build machines and release settings, our internal working
notes, and the question sets we use to evaluate research. The build scripts are
in this copy, but they expect files that are not. The reasons are in
[`docs/what-is-not-open.md`](docs/what-is-not-open.md).

`EXPORT_MANIFEST.json` lists the files of this copy. `SPDX_REPORT.json` counts
the files that had no licence line of their own.

The apps we publish use our servers, and some of their cloud features are paid.
An app you build yourself does not connect to our servers. The Unbound Connector
does: once installed as a service, it checks `unboundchat.net` for a signed
update every day, and again 10 to 15 minutes after the machine starts. To turn
that off, run one of these after installing. The command also checks once, and
can install an update and restart the service:

```sh
unbound-connector install --user --no-auto-update
sudo unbound-connector install --system --no-auto-update   # system service
```

On a server that the app set up, add
`--config /home/unbound/.config/unbound-connector/config.json` to the second
command. `install.sh` does not accept `--no-auto-update`.

## How the code is laid out

| Folder | What is in it |
| --- | --- |
| `lib/features/` | Screens and their state, one folder per feature |
| `lib/services/` | The engines: chat requests, agent, sync, storage, backup |
| `lib/core/` | Configuration, database, errors, logging, shared basics |
| `lib/shared/` | Widgets and helpers used by several features |
| `lib/l10n/` | Translations |
| `packages/`, `third_party/` | Local packages and patched dependencies |
| `connector/` | Unbound Connector, runs next to your own agent (Bun, TypeScript) |
| `relay/` | Relay between the app and the connector (Cloudflare Worker) |
| `protocol/` | The message format that the app and connector share |
| `supabase/` | Database migrations and server functions for accounts and sync |
| `website/`, `admin/` | The website and the operator console |
| `test/`, `integration_test/` | Tests for the app |
| `tool/` | Build and maintenance scripts. Some need files that are not here |

The name, street address and support mail in `website/` are examples, and the
web address is ours. Replace them all with your own before you put the website
online: requests for help and account deletion go to that mail address.

The main libraries are Riverpod for state, Drift with SQLite and SQLCipher for
the database, and Dio for network requests. Supabase is optional and used for
accounts and sync. Sentry is optional and used for crash reports.

Screens do not call `lib/services/` directly. They go through providers. This
and other code rules are in
[`docs/engineering-standards.md`](docs/engineering-standards.md).

To go deeper, start with [the architecture page](docs/architecture.md). It shows
the parts, where data is kept and how a message travels. Then:

- [how sync works](docs/sync_protocol.md) and
  [several devices at once](docs/multi_device_coordination.md)
- [how the agent runs tools](docs/tool_execution.md)
- [how backups are encrypted](docs/backup_encryption.md)
- [the app and connector protocol](protocol/README.md) and its
  [threat model](protocol/threat-model.md)
- [the connector](connector/README.md) and [the relay](relay/README.md)

## Quickstart

This builds a debug app for Linux and, if you like, for Android. If you start
from an empty computer, [`docs/building.md`](docs/building.md) has the commands
that install every tool below.

### Prerequisites

- A copy of this source and a 64-bit Intel or AMD Linux desktop. We build on
  Ubuntu 24.04. Run the app as your normal user, with D-Bus and an unlocked
  keyring such as GNOME Keyring, because the app keeps its keys there.
- **Flutter 3.44.5 stable**, including its bundled Dart **3.12.2**, with
  `flutter` and `dart` on `PATH`. The exact version is in
  [`.flutter-version`](.flutter-version). [`pubspec.yaml`](pubspec.yaml)
  allows Dart `^3.9.0`, but other Flutter versions are not checked.
- Basic tools: `curl`, `git`, `unzip`, `xz-utils`. A clean Ubuntu has none of
  them.
- Linux build packages: `clang`, `cmake` (3.13 or newer), `ninja-build`,
  `pkg-config`, `libgtk-3-dev`, `libsecret-1-dev`,
  `libayatana-appindicator3-dev`, `libkeybinder-3.0-dev`,
  `libcurl4-openssl-dev`, `liblzma-dev`, `libgstreamer1.0-dev`,
  `libgstreamer-plugins-base1.0-dev` and `libsqlcipher-dev`. The full build
  image is [`tool/linux/Containerfile`](tool/linux/Containerfile).
- For Android only: **JDK 17** and the Android SDK with accepted licences,
  platform **36**, build tools, and NDK **29.0.13846066**. The first build
  downloads [more Android parts](docs/building.md#android-from-an-empty-computer)
  and needs about 7 GB of memory.
- Internet access for the first build. Flutter packages, PDFium, SQLCipher,
  Sentry's native sources and Gradle are downloaded then. The `--no-pub` flag
  below skips only the Flutter package step, not the other downloads.

The commands use `config/example.json`, which contains no server addresses and
no keys. You do **not** need API keys, a Supabase project, Firebase files, OAuth
secrets, a Sentry token or a signing key. Do not put real values into the
example file.

### Build, test and run

Run the steps in order from the folder that contains `pubspec.yaml`. Generated
Dart files are already in the source, so there is no generation step.

1. Check the Flutter version, then download the packages:

   ```bash
   flutter --version
   flutter pub get
   ```

   The version must be 3.44.5.

2. Build the Linux debug app:

   ```bash
   flutter build linux --debug --no-pub --dart-define-from-file=config/example.json
   ```

3. Run one small test file:

   ```bash
   flutter test --no-pub test/unit/utils/utf16_sanitizer_test.dart
   ```

4. Start the app.

   **Is UnboundChat already installed on this computer? Then first log in as
   another user of the system.** This build opens the same chats and the same
   keys as the installed app.

   ```bash
   ./build/linux/x64/debug/bundle/unboundchat
   ```

   To chat, add a provider key under API Keys in Settings, or your own server
   under Self-Hosted Models. In the message field, Enter starts a new line and
   Shift+Enter sends. Close the window to get the terminal back.

5. Build the Android debug app, if you want it:

   ```bash
   flutter build apk --debug --no-pub --flavor playPublic --dart-define-from-file=config/example.json
   ```

   The file is `build/app/outputs/flutter-apk/app-playpublic-debug.apk`. The
   flavor name must be `playPublic`. The `internalStaging` flavor needs a file
   that is not in this copy.

Debug builds are the supported way to try this source. A Linux release build
stops without a separately prepared browser runtime, and an Android release
build needs your own signing key. See
[release builds](docs/building.md#release-builds). A release build can also
behave differently: for example, it can keep unsent diagnostic reports on the
device even when there is nowhere to send them.

With `config/example.json`, no Supabase or Sentry endpoint is configured, so
the app has no destination for telemetry or crash reports. That is not a
promise that nothing is stored: chats, settings and local logs stay on the
device.

Some features do not work in such a build. They are listed in
[known issues](KNOWN_ISSUES.md#only-in-builds-from-this-source).

### Checks

[`CONTRIBUTING.md`](CONTRIBUTING.md) lists the analysis, format and test
commands that the public workflow
[`.github/workflows/public-ci.yml`](.github/workflows/public-ci.yml) runs, and
the folder to run each one from. Run the ones your change affects, not a full
suite.

## With or without a server

**Without any server** the app is a local chat app. Chats with your own key or
your own model server work, and so do local files and backups. Sign-in and sync
show **Not configured**. This is what the quickstart builds.

**With your own Supabase project** you can work towards accounts and sync. There
is no complete, tested guide. What exists and what to expect is in
[`docs/building.md`](docs/building.md#your-own-supabase-project).

**With your own relay** the app can reach an agent on your computer from
elsewhere. This is not a ready-made setup either. What exists is in
[`docs/building.md`](docs/building.md#your-own-relay).

## Build profiles

A build profile is a JSON file with server addresses and public client IDs. A
build with no profile is local only. `config/example.json` does the same:

```bash
flutter run --flavor playPublic --dart-define-from-file=config/example.json
```

The flavor is needed only on Android. On desktop, leave `--flavor playPublic`
out. If UnboundChat is already installed on this computer, first log in as
another user of the system: this build can open the chats and keys of the
installed app, and change them.

To use your own server, copy `config/example.json` to `config/production.json`
and keep every field. Set `UNBOUND_BACKEND_PROFILE` to `production` and fill in
your values. The app checks the file before any service starts and refuses a
wrong or incomplete one. The rules are in
[`lib/core/config/backend_build_profile.dart`](lib/core/config/backend_build_profile.dart).

Everything in the profile is compiled into the app, and anyone who has the app
can read it. Never put a service-role key, an OAuth client secret, a signing
password or an admin token there. Git does not ignore `config/production.json`,
so take care not to commit it.

In a build with your own profile, users can turn optional reporting on or off
in Settings.

Android also reads the profile while building and takes its application ID from
it. It looks for `config/production.json`. For another path, set
`ORG_GRADLE_PROJECT_unboundBuildProfile=../config/<profile>.json` as well as
`--dart-define-from-file=config/<profile>.json`. The first path starts from the
`android/` folder. Both must name the same file.

`--dart-define=UNBOUND_DISABLE_HERMES=true` turns the relay off without a change
to the profile.

If you publish a fork, use your own name and icon. The MIT licence does not
cover ours, see [`TRADEMARKS.md`](TRADEMARKS.md). For the Microsoft Store,
`pubspec.yaml` holds our publisher details. A fork must replace that metadata
with its own before packaging MSIX.

### Apple native identity migration

The Dart part of the app reads your profile on iOS and macOS too. The Xcode
projects do not: our bundle ID, URL schemes and background task ID are
still written in them. To sign an Apple build of your own, you have to replace
these by hand. A wrong value breaks sign-in or background work. The list of
places is in [`docs/building.md`](docs/building.md#ios-and-macos).

## License

The project's own code, including `protocol/`, is available under the MIT
licence in [`LICENSE`](LICENSE). Third-party components keep their own licences
and notices, listed in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) and
[`docs/oss/asset-licenses.md`](docs/oss/asset-licenses.md). The MIT licence
does not grant trademark rights; see [`TRADEMARKS.md`](TRADEMARKS.md).
