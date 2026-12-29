# Building UnboundChat

This page has the longer build instructions. If your computer is already set
up, the [README quickstart](../README.md#quickstart) is enough.

All commands are for Ubuntu 24.04 on a 64-bit Intel or AMD computer, the system
we build on. Other systems may work, but these commands are not checked there.

- [Linux from an empty computer](#linux-from-an-empty-computer)
- [Android from an empty computer](#android-from-an-empty-computer)
- [Windows](#windows)
- [iOS and macOS](#ios-and-macos)
- [Release builds](#release-builds)
- [Your own Supabase project](#your-own-supabase-project)
- [Your own relay](#your-own-relay)
- [When a build fails](#when-a-build-fails)

## Linux from an empty computer

Install the tools and libraries. A clean Ubuntu 24.04 has none of the first four:

```bash
sudo apt-get update
sudo apt-get install -y curl git unzip xz-utils \
  clang cmake ninja-build pkg-config \
  libgtk-3-dev libsecret-1-dev libayatana-appindicator3-dev \
  libkeybinder-3.0-dev libcurl4-openssl-dev liblzma-dev \
  libgstreamer1.0-dev libgstreamer-plugins-base1.0-dev libsqlcipher-dev
```

Install the exact Flutter version into your home folder:

```bash
cd ~
curl -fLO https://storage.googleapis.com/flutter_infra_release/releases/stable/linux/flutter_linux_3.44.5-stable.tar.xz
tar xf flutter_linux_3.44.5-stable.tar.xz
export PATH="$HOME/flutter/bin:$PATH"
flutter --version
```

The last command must print 3.44.5. Add the `export` line to your shell profile
to keep it for new terminals.

**If UnboundChat is already installed on this computer, log in as another user
of the system before you start the build.** It has the same application ID as
the installed app, so it opens the same chats and the same keys, and can change
them. Another `XDG_DATA_HOME` is not enough: it moves the chats, but the keys
stay in the same keyring.

Go to the folder that contains `pubspec.yaml` and build:

```bash
flutter pub get
flutter build linux --debug --no-pub --dart-define-from-file=config/example.json
./build/linux/x64/debug/bundle/unboundchat
```

On a clean Ubuntu 24.04 with 4 processor cores, the first build took 11.5
minutes. It can print `ERROR: File modified during build. Build must be rerun.`
If `✓ Built` follows, the build worked.

The app needs a desktop session with D-Bus and an unlocked keyring.
A normal Ubuntu desktop has both. On a minimal system, install `gnome-keyring`,
`dbus-x11`, `xdg-desktop-portal` and `xdg-desktop-portal-gtk`. The two portal
packages open the window where you choose a file. Without them you cannot attach
a file to a chat, and the app only says "Wait a moment and try again."

For sound, video and speech, the packages we use are in
[`tool/linux/Containerfile`](../tool/linux/Containerfile).

## Android from an empty computer

First install Flutter as above. Then install Java 17:

```bash
sudo apt-get install -y openjdk-17-jdk-headless
export JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64
```

Android Studio can install the Android SDK for you. Without it, download
"Command line tools only" for Linux from
<https://developer.android.com/studio#command-line-tools-only>, then unpack it
where the SDK expects it. Use the name of the file you downloaded:

```bash
export ANDROID_HOME="$HOME/android-sdk"
mkdir -p "$ANDROID_HOME/cmdline-tools"
unzip -q commandlinetools-linux-*_latest.zip -d "$ANDROID_HOME/cmdline-tools"
mv "$ANDROID_HOME/cmdline-tools/cmdline-tools" "$ANDROID_HOME/cmdline-tools/latest"
export PATH="$ANDROID_HOME/cmdline-tools/latest/bin:$ANDROID_HOME/platform-tools:$PATH"
```

Install the parts the app needs, and accept the licences:

```bash
sdkmanager --licenses
sdkmanager "platform-tools" "platforms;android-36" "build-tools;36.0.0" "ndk;29.0.13846066"
flutter config --android-sdk "$ANDROID_HOME"
flutter doctor -v
```

Build from the folder that contains `pubspec.yaml`:

```bash
flutter pub get
flutter build apk --debug --no-pub --flavor playPublic --dart-define-from-file=config/example.json
```

To install the result on a phone with USB debugging, or on a running emulator:

```bash
adb install build/app/outputs/flutter-apk/app-playpublic-debug.apk
```

The app installs as `org.example.unboundchat`, so it can sit next to the
published app. Before you reset a password in the published app, turn this debug
app off: both can open the link from the email. Run
`adb shell pm disable-user --user 0 org.example.unboundchat` before the reset
and `adb shell pm enable --user 0 org.example.unboundchat` after it. If you
uninstall it instead, its chats are lost.

The first build also downloads Android parts that are not in the list above:
NDK 28.2.13676358, platforms 31, 34 and 35, build tools 35.0.0 and CMake 3.22.1.
Leave time and disk space for them.

In our test with 4 processor cores and 10 GB of memory, the build used up to 6.9
GB. It took 12 minutes, but an earlier stopped build had already done part of the
work, so expect a first build to take longer.

## Windows

Install Flutter 3.44.5 and Visual Studio with the "Desktop development with
C++" workload, then run this in the source folder:

```powershell
flutter pub get
flutter build windows --debug --no-pub --dart-define-from-file=config/example.json
```

**If UnboundChat is already installed on this computer, start the build from
another Windows account.** It may open the same chats and keys as the installed
app, and change them. The version from the Microsoft Store usually keeps its
data apart, but we have not checked this.

We build the app for Windows, but these exact commands have not been checked
from a copy of this source on a new computer.

## iOS and macOS

You need a Mac with Xcode and CocoaPods. The lowest supported versions are iOS
15 and macOS 13. We have not checked a build from a copy of this source.

The Xcode projects still contain our bundle IDs and an invented team ID. To sign
with your own Apple account, replace all of these together:

- the team ID and bundle IDs in `ios/Runner.xcodeproj/project.pbxproj` and
  `macos/Runner.xcodeproj/project.pbxproj`
- the bundle ID in `macos/Runner/Configs/AppInfo.xcconfig`
- the URL schemes for sign-in in `ios/Runner/Info.plist` and
  `macos/Runner/Info.plist`
- the background task ID in `ios/Runner/Info.plist` and in the Swift code that
  registers it
- the keychain groups in the entitlements files
- the signing certificate and the provisioning profiles: signing is manual and
  names ours, so put the names of your own in both `project.pbxproj` files and
  in `ios/ExportOptions.plist` and `macos/ExportOptions.plist`

Use the same bundle ID in `UNBOUND_APPLE_BUNDLE_ID` in your build profile.

## Release builds

**Android.** A release build stops unless `android/key.properties` exists and
names your own keystore. It needs `keyAlias`, `keyPassword`, `storeFile` and
`storePassword`. Git ignores this file. The path in `storeFile` starts from
`android/app/`.

**Linux.** A build that is not a debug build stops unless
`UNBOUND_BROWSER_BUNDLE` points to a prepared browser runtime. That runtime
contains a patched Chromium. The patch and the build settings are in this
source, but the finished binary is not. See
[`tool/linux/README_browser_runtime.md`](../tool/linux/README_browser_runtime.md).

The scripts named `tool/build_*.dart` are for our own releases. They expect
files that are not in this copy.

## Your own Supabase project

You need this only for accounts and sync. The app works without it.

**There is no complete, tested guide.** We have not set up a new hosted project
from this copy. We have checked only that all migrations apply in order to an
empty PostgreSQL 16 database that imitates the parts Supabase provides. Until
you have checked your own server yourself, do not trust it with people's data.

This is what the copy has:

| Part | Where |
| --- | --- |
| Database | `supabase/migrations/` |
| Server functions | `supabase/functions/`, see [its README](../supabase/functions/README.md) |
| Settings of the functions, and notes on sign-in and password reset | [`supabase/config.toml`](../supabase/config.toml) |
| Web page for password reset | `website/app/auth-callback/`, served by [`website/worker/index.ts`](../website/worker/index.ts) |
| File storage | [Sync blobs](s3_sync_blobs.md) |
| Rules for the build profile | [`backend_build_profile.dart`](../lib/core/config/backend_build_profile.dart) |

These parts do not work until you set them up. Read the files above first:

- **Sign-in and password reset.** The addresses and the URL scheme in the code
  are ours. The comments in `supabase/config.toml` and the code in
  `website/worker/index.ts` show what the reset page needs to be safe.
- **Email confirmation.** Accounts with a 12-word phrase work only with
  confirmation off, for the whole project. Then anyone can register an address
  that is not theirs. If you do not need such accounts, leave it on.
- **Sync.** The database accepts it only from accounts with a subscription, a
  trial or a manual grant in `user_subscriptions`.
- **Account deletion.** It does not start without your own relay.
- **Cleanup of deleted accounts and files.** The scheduled jobs are in the
  migrations and do nothing until you configure them.

## Your own relay

The relay passes encrypted messages between the app and an Unbound Connector on
another computer. You do not need it for normal chats.

There is no complete guide for this either, and we have not tried it from this
copy. This is what exists:

- **On one Linux computer**, [`dev/README.md`](../dev/README.md) describes a
  local setup with Docker, with no relay and no account. It says which parts are
  not proven yet.
- **Over the internet**, `relay/` is a Cloudflare Worker, see
  [its README](../relay/README.md). It needs your own Supabase project and your
  own keys. Our deployment files are not in this copy.
- **The witness** is a separate service that signs a record of secure messages,
  so that a relay cannot quietly roll history back. The connector knows only the
  keys for ours. Without your own, secure actions are refused.

## When a build fails

| Message or sign | What to do |
| --- | --- |
| Strange errors in Flutter or package code | Check that `flutter --version` prints 3.44.5 |
| A Linux package is not found by CMake | Compare your packages with the list above |
| `Set UNBOUND_BROWSER_BUNDLE to the output of ...` | You started a Linux release or profile build. Use `--debug` |
| `android/key.properties is missing` | You started an Android release build. Use `--debug` or add your own key |
| `Public Android build profile does not match its file.` | The file in `--dart-define-from-file` is not the one Gradle reads. See [build profiles](../README.md#build-profiles) |
| `ERROR: File modified during build. Build must be rerun.` | If the last line says `✓ Built` (or the tests pass), nothing failed. The first build can print this once |
| A download fails during the build | The first build needs the internet, even with `--no-pub` |
