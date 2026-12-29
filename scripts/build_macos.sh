#!/bin/bash
# SPDX-License-Identifier: MIT
# Build macOS app and Archive
# Usage: ./scripts/build_macos.sh [--skip-clean] [--debug] [--export] [--upload] [--archive-only] [--skip-sentry-upload] [--hermes-environment=off|production]
#   --archive-only  Export a Store package using installed signing profiles only.
#                   No provisioning updates, ASC credentials or Store upload.
#                   Required Sentry symbol upload is retained.
#   --skip-clean  Skip cleaning build folder
#   --debug       Build debug instead of release
#   --guest-admission=true|false  Opt in to Guest admission (default: false).
#   --export      Build/export a signed Mac App Store .pkg without publishing.
#                 Uses the same signing prerequisites as --upload.
#   --upload      Build a signed Mac App Store .pkg and upload to App Store
#                 Connect via altool. Requires scripts/.appstoreconnect and
#                 the Mac App Store cert/profile (run scripts/setup_macos_signing.py)

set -euo pipefail

# Native Apple toolchain steps never need the Sentry auth token, and Xcode's
# shell-script-phase environment reporting copies the inherited environment
# into verbose build logs and DerivedData task-cache metadata. Every Flutter,
# xcodebuild, xcrun and codesign invocation therefore runs with
# SENTRY_AUTH_TOKEN removed from the child environment, and the token is
# loaded only inside the subshell that performs the required Sentry uploads.

SKIP_CLEAN=false
DEBUG_BUILD=false
UPLOAD=false
ARCHIVE_ONLY=false
SKIP_SENTRY_UPLOAD=false
HERMES_ENVIRONMENT=off
HERMES_ENVIRONMENT_SET=false
GUEST_ADMISSION_ARGS=()
GUEST_ADMISSION_SET=false
EXPORT=false

for arg in "$@"; do
  case $arg in
    --skip-clean) SKIP_CLEAN=true ;;
    --debug) DEBUG_BUILD=true ;;
    --upload) UPLOAD=true ;;
    --archive-only) ARCHIVE_ONLY=true ;;
    --export) EXPORT=true ;;
    --skip-sentry-upload) SKIP_SENTRY_UPLOAD=true ;;
    --guest-admission=*)
      if [ "$GUEST_ADMISSION_SET" = true ]; then
        echo "ERROR: Duplicate Guest admission option." >&2
        exit 1
      fi
      case "${arg#--guest-admission=}" in
        true|false) ;;
        *) echo "ERROR: Guest admission must be true or false." >&2; exit 1 ;;
      esac
      GUEST_ADMISSION_SET=true
      GUEST_ADMISSION_ARGS=("$arg")
      ;;
    --hermes-environment=*)
      if [ "$HERMES_ENVIRONMENT_SET" = true ]; then
        echo "ERROR: Duplicate Hermes environment option." >&2
        exit 1
      fi
      HERMES_ENVIRONMENT_SET=true
      HERMES_ENVIRONMENT="${arg#--hermes-environment=}"
      case "$HERMES_ENVIRONMENT" in
        off|production) ;;
        *) echo "ERROR: Hermes environment must be off or production." >&2; exit 1 ;;
      esac
      ;;
    *) echo "Unknown option: $arg"; exit 1 ;;
  esac
done

if [ "$EXPORT" = true ] && [ "$UPLOAD" = true ]; then
  echo "ERROR: Choose --export or --upload, not both." >&2
  exit 1
fi
if [ "$DEBUG_BUILD" = true ] && { [ "$EXPORT" = true ] || [ "$UPLOAD" = true ]; }; then
  echo "ERROR: Debug builds cannot export or upload Store packages." >&2
  exit 1
fi

if [ "$ARCHIVE_ONLY" = true ] && { [ "$DEBUG_BUILD" = true ] || [ "$UPLOAD" = true ] || [ "$SKIP_SENTRY_UPLOAD" = true ]; }; then
  echo "ERROR: --archive-only cannot combine with debug, simulator, upload or skipping Sentry." >&2
  exit 1
fi
if [ "$ARCHIVE_ONLY" = true ] && [ "$EXPORT" = true ]; then
  echo "ERROR: Choose --archive-only or --export, not both." >&2
  exit 1
fi

# Respect an explicitly selected SDK; Homebrew may contain an older Flutter.
if ! command -v flutter >/dev/null 2>&1 || ! command -v dart >/dev/null 2>&1; then
  if [ -x /opt/homebrew/bin/brew ]; then
    if ! APPLE_BREW_ENV="$(/opt/homebrew/bin/brew shellenv)"; then
      echo "ERROR: Homebrew could not prepare the Apple build toolchain." >&2
      exit 1
    fi
    eval "$APPLE_BREW_ENV"
  fi
fi
if ! command -v flutter >/dev/null 2>&1 || ! command -v dart >/dev/null 2>&1; then
  echo "ERROR: Flutter and Dart must be available on PATH before building." >&2
  exit 1
fi

PROJECT_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_ROOT"
# shellcheck disable=SC1091
source "$PROJECT_ROOT/scripts/sentry_cli.sh"

# Resolve only Dart defines; Android flavor arguments do not apply on Apple.
HERMES_ARTIFACT=store
if [ "$DEBUG_BUILD" = true ]; then HERMES_ARTIFACT=development; fi
HERMES_OUTPUT="$(dart run tool/resolve_hermes_build_settings.dart \
  "--environment=$HERMES_ENVIRONMENT" "--artifact=$HERMES_ARTIFACT" \
  --defines-file=config/production.json --dart-defines-only \
  ${GUEST_ADMISSION_ARGS[@]+"${GUEST_ADMISSION_ARGS[@]}"})"
HERMES_ARGS=()
while IFS= read -r line; do
  HERMES_ARGS+=("$line")
done <<< "$HERMES_OUTPUT"
HERMES_ARGS+=("--dart-define=UNBOUND_AI_SAFETY_POLICY=store")

# Get version from pubspec.yaml
VERSION=$(grep '^version:' pubspec.yaml | sed 's/version: *\([0-9]*\.[0-9]*\.[0-9]*\).*/\1/')
BUILD_NUMBER=$(grep '^version:' pubspec.yaml | sed 's/.*+\([0-9]*\)/\1/')

echo "========================================"
echo " UnboundChat macOS Build v${VERSION}+${BUILD_NUMBER}"
echo "========================================"
echo ""

# ─── Clean ──────────────────────────────────────────────────────────
if [ "$SKIP_CLEAN" = false ]; then
  echo "Cleaning macOS build artifacts..."
  rm -rf "build/macos/Build/Products/Release"
  rm -rf "build/macos/Build/Products/Debug"
  echo "  Done."
  echo ""
fi

# ─── Symbol Directory ──────────────────────────────────────────────
SYMBOL_DIR="$PROJECT_ROOT/build/symbols/macos"
OBFUSCATION_MAP="$SYMBOL_DIR/obfuscation.map.json"
if [ "$DEBUG_BUILD" = false ]; then
  # Flutter does not track the obfuscation map as an AOT output. A cached
  # snapshot can skip writing it after the symbol directory is cleared.
  rm -rf .dart_tool/flutter_build build/macos/Build/Products/Release \
    build/macos/archive "$SYMBOL_DIR"
fi
mkdir -p "$SYMBOL_DIR"

upload_sentry_symbols() {
  local archive_path="${1:-}"

  if [ "$SKIP_SENTRY_UPLOAD" = true ]; then
    echo ""
    echo "  Sentry: symbol upload skipped by --skip-sentry-upload"
    return
  fi

  echo ""
  echo "Uploading debug symbols to Sentry..."
  # Subshell: the exported token dies with it, so no later native command in
  # this script can inherit it. A failure still propagates under set -e.
  (
    load_sentry_config "$PROJECT_ROOT"
    SENTRY_CLI="$(repo_sentry_cli "$PROJECT_ROOT")"
    set_sentry_cli_global_args
    "$SENTRY_CLI" ${SENTRY_GLOBAL_ARGS[@]+"${SENTRY_GLOBAL_ARGS[@]}"} debug-files upload \
      --org "${SENTRY_ORG:-}" \
      --project "${SENTRY_PROJECT:-}" \
      "$SYMBOL_DIR"
    "$SENTRY_CLI" ${SENTRY_GLOBAL_ARGS[@]+"${SENTRY_GLOBAL_ARGS[@]}"} debug-files upload \
      --org "${SENTRY_ORG:-}" \
      --project "${SENTRY_PROJECT:-}" \
      "$OBFUSCATION_MAP"
    if [ -n "$archive_path" ]; then
      dsym_dir="$archive_path/dSYMs"
      if [ -d "$dsym_dir" ] && [ "$(ls -A "$dsym_dir")" ]; then
        "$SENTRY_CLI" ${SENTRY_GLOBAL_ARGS[@]+"${SENTRY_GLOBAL_ARGS[@]}"} debug-files upload \
          --org "${SENTRY_ORG:-}" \
          --project "${SENTRY_PROJECT:-}" \
          "$dsym_dir"
      fi
    fi
  )
}

# ─── Build ──────────────────────────────────────────────────────────
if [ "$DEBUG_BUILD" = true ]; then
  echo "Building macOS debug..."
  env -u SENTRY_AUTH_TOKEN flutter build macos --debug "${HERMES_ARGS[@]}"
  APP_PATH="$PROJECT_ROOT/build/macos/Build/Products/Debug/unboundchat.app"
  echo ""
  echo "========================================"
  echo " macOS debug build complete!"
  echo "========================================"
  echo "  App: $APP_PATH"
  echo "  Launch: open \"$APP_PATH\""
  exit 0
fi

# ─── Mac App Store export/upload mode ─────────────────────────────────────
if [ "$ARCHIVE_ONLY" = true ] || [ "$EXPORT" = true ] || [ "$UPLOAD" = true ]; then
  SIGNING_ARGS=()
  if [ "$ARCHIVE_ONLY" = false ]; then
    ASC_CONFIG="$PROJECT_ROOT/scripts/.appstoreconnect"
    if [ ! -f "$ASC_CONFIG" ]; then
      echo "ERROR: Signed Store export requires $ASC_CONFIG"
      exit 1
    fi
    # shellcheck disable=SC1090
    source "$ASC_CONFIG"
    if [ -z "${ASC_KEY_ID:-}" ] || [ -z "${ASC_ISSUER_ID:-}" ]; then
      echo "ERROR: App Store Connect signing configuration is incomplete." >&2
      exit 1
    fi
    P8_PATH="$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8"
    if [ ! -f "$P8_PATH" ]; then
      echo "ERROR: API key not found at $P8_PATH"
      exit 1
    fi
    SIGNING_ARGS=(-allowProvisioningUpdates
      -authenticationKeyPath "$P8_PATH"
      -authenticationKeyID "$ASC_KEY_ID"
      -authenticationKeyIssuerID "$ASC_ISSUER_ID")
  fi

  if [ ! -f "macos/ExportOptions.plist" ]; then
    echo "ERROR: macos/ExportOptions.plist missing"
    exit 1
  fi

  echo "Building macOS for Mac App Store..."
  echo "  → Step 1/3: flutter build macos --release --config-only"
  # Use --config-only to generate Flutter build artifacts without invoking
  # xcodebuild's signing — step 2 applies the selected signing mode.
  env -u SENTRY_AUTH_TOKEN flutter build macos --release \
    --obfuscate \
    --split-debug-info="$SYMBOL_DIR" \
    --extra-gen-snapshot-options=--save-obfuscation-map="$OBFUSCATION_MAP" \
    --config-only "${HERMES_ARGS[@]}"

  ARCHIVE_PATH="$PROJECT_ROOT/build/macos/archive/Runner.xcarchive"
  if [ "$ARCHIVE_ONLY" = true ]; then rm -rf "$ARCHIVE_PATH"; fi
  mkdir -p "$(dirname "$ARCHIVE_PATH")"

  echo ""
  echo "  → Step 2/3: xcodebuild archive (configured Store signing)"
  # Note: signing settings for the Runner target live in
  # macos/Runner.xcodeproj/project.pbxproj. Don't pass them on the CLI
  # because that leaks to Pods targets which can't sign.
  env -u SENTRY_AUTH_TOKEN xcodebuild archive \
    -workspace macos/Runner.xcworkspace \
    -scheme Runner \
    -configuration Release \
    -archivePath "$ARCHIVE_PATH" \
    -destination "generic/platform=macOS" \
    ${SIGNING_ARGS[@]+"${SIGNING_ARGS[@]}"}

  # Checked here, not after --config-only: that step only writes the Xcode
  # configuration and never invokes gen_snapshot, so the map does not exist
  # until xcodebuild has actually compiled the Dart AOT snapshot.
  if [ ! -f "$OBFUSCATION_MAP" ]; then
    echo "ERROR: Obfuscation map not found at $OBFUSCATION_MAP"
    exit 1
  fi

  echo ""
  if [ "$ARCHIVE_ONLY" = true ]; then
    if ! ls "$SYMBOL_DIR"/*.symbols >/dev/null 2>&1 ||
        [ ! -s "$OBFUSCATION_MAP" ] ||
        [ ! -d "$ARCHIVE_PATH/dSYMs" ] ||
        [ -z "$(ls -A "$ARCHIVE_PATH/dSYMs")" ]; then
      echo "ERROR: Archive is missing required fresh symbols or dSYMs." >&2
      exit 1
    fi
  fi
  echo "  → Step 3/3: xcodebuild -exportArchive (creating signed .pkg)"
  PKG_OUT_DIR="$PROJECT_ROOT/build/macos/pkg"
  rm -rf "$PKG_OUT_DIR"
  mkdir -p "$PKG_OUT_DIR"
  env -u SENTRY_AUTH_TOKEN xcodebuild -exportArchive \
    -archivePath "$ARCHIVE_PATH" \
    -exportOptionsPlist macos/ExportOptions.plist \
    -exportPath "$PKG_OUT_DIR" \
    ${SIGNING_ARGS[@]+"${SIGNING_ARGS[@]}"}

  PKG_FILE=$(ls "$PKG_OUT_DIR"/*.pkg 2>/dev/null | head -1)
  if [ -z "$PKG_FILE" ]; then
    echo "ERROR: No .pkg produced"
    exit 1
  fi
  echo ""
  echo "  ✓ PKG: $PKG_FILE"

  # Archive to releases dir
  RELEASE_DIR="${UNBOUND_RELEASE_OUTPUT_ROOT:-$PROJECT_ROOT/releases}/v${VERSION}/macos"
  mkdir -p "$RELEASE_DIR"
  cp "$PKG_FILE" "$RELEASE_DIR/UnboundChat-${VERSION}.pkg"

  mkdir -p "$RELEASE_DIR/symbols"
  cp -R "$SYMBOL_DIR"/. "$RELEASE_DIR/symbols/"
  if [ -d "$ARCHIVE_PATH/dSYMs" ]; then
    cp -R "$ARCHIVE_PATH/dSYMs" "$RELEASE_DIR/"
  fi
  upload_sentry_symbols "$ARCHIVE_PATH"

  if [ "$UPLOAD" = true ]; then
    # Upload
    echo ""
    echo "========================================"
    echo " Uploading to App Store Connect..."
    echo "========================================"
    env -u SENTRY_AUTH_TOKEN xcrun altool --upload-app \
      --type macos \
      --file "$PKG_FILE" \
      --apiKey "$ASC_KEY_ID" \
      --apiIssuer "$ASC_ISSUER_ID"

    echo ""
    echo "  Upload complete. Build will appear in App Store Connect"
    echo "  → TestFlight after Apple processing (typically 10–30 minutes)."
    echo ""
  fi
  echo "========================================"
  echo " macOS Mac App Store build complete!"
  echo "========================================"
  echo "  Version: ${VERSION}+${BUILD_NUMBER}"
  echo "  PKG: $RELEASE_DIR/UnboundChat-${VERSION}.pkg"
  PKG_SIZE=$(du -h "$PKG_FILE" | cut -f1)
  echo "  Size: $PKG_SIZE"
  exit 0
fi

# Release build
echo "Building macOS release..."
env -u SENTRY_AUTH_TOKEN flutter build macos --release \
  --obfuscate \
  --split-debug-info="$SYMBOL_DIR" \
  --extra-gen-snapshot-options=--save-obfuscation-map="$OBFUSCATION_MAP" \
  "${HERMES_ARGS[@]}"

if [ ! -f "$OBFUSCATION_MAP" ]; then
  echo "ERROR: Obfuscation map not found at $OBFUSCATION_MAP"
  exit 1
fi

APP_PATH="$PROJECT_ROOT/build/macos/Build/Products/Release/unboundchat.app"

if [ ! -d "$APP_PATH" ]; then
  echo "ERROR: Build failed - app bundle not found at $APP_PATH"
  exit 1
fi

# ─── Verify Code Signing ───────────────────────────────────────────
echo ""
echo "Checking code signature..."
if env -u SENTRY_AUTH_TOKEN codesign --verify --deep --strict "$APP_PATH" 2>/dev/null; then
  SIGNING_INFO=$(env -u SENTRY_AUTH_TOKEN codesign -dv "$APP_PATH" 2>&1 | grep "Authority" | head -1 || echo "  Signed (details unavailable)")
  echo "  Signed: $SIGNING_INFO"
else
  echo "  WARNING: App is not signed or signature is invalid."
  echo "  This is expected if no Apple Developer Team ID is configured."
  echo "  The app will work locally but cannot be distributed."
fi

# ─── Archive Release Artifacts ──────────────────────────────────────
RELEASE_DIR="${UNBOUND_RELEASE_OUTPUT_ROOT:-$PROJECT_ROOT/releases}/v${VERSION}/macos"
mkdir -p "$RELEASE_DIR"

# Create a ZIP of the .app for distribution
echo ""
echo "Creating release archive..."
(cd "$(dirname "$APP_PATH")" && ditto -c -k --keepParent "$(basename "$APP_PATH")" "$RELEASE_DIR/UnboundChat-${VERSION}-macos.zip")
echo "  ZIP: $RELEASE_DIR/UnboundChat-${VERSION}-macos.zip"

# Create DMG
echo "Creating DMG..."
DMG_PATH="$RELEASE_DIR/UnboundChat-${VERSION}.dmg"
hdiutil create -volname "UnboundChat" -srcfolder "$APP_PATH" -ov -format UDZO "$DMG_PATH" 2>/dev/null
if [ -f "$DMG_PATH" ]; then
  echo "  DMG: $DMG_PATH"
fi

# Copy symbols
if [ -d "$SYMBOL_DIR" ] && [ "$(ls -A "$SYMBOL_DIR")" ]; then
  mkdir -p "$RELEASE_DIR/symbols"
  cp -r "$SYMBOL_DIR"/* "$RELEASE_DIR/symbols/"
  echo "  Symbols: $RELEASE_DIR/symbols/"
fi

# ─── Sentry Upload ─────────────────────────────────────────────────
upload_sentry_symbols

# ─── Summary ────────────────────────────────────────────────────────
echo ""
echo "========================================"
echo " macOS build complete!"
echo "========================================"
echo "  Version: ${VERSION}+${BUILD_NUMBER}"
echo "  App: $APP_PATH"
echo "  Release dir: $RELEASE_DIR"
if [ -f "$RELEASE_DIR/UnboundChat-${VERSION}-macos.zip" ]; then
  SIZE=$(du -h "$RELEASE_DIR/UnboundChat-${VERSION}-macos.zip" | cut -f1)
  echo "  ZIP size: $SIZE"
fi
if [ -f "$DMG_PATH" ]; then
  SIZE=$(du -h "$DMG_PATH" | cut -f1)
  echo "  DMG size: $SIZE"
fi
echo ""
echo "  Launch: open \"$APP_PATH\""
echo ""
