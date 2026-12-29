#!/bin/bash
# SPDX-License-Identifier: MIT
# Build iOS IPA and Archive (and optionally upload to App Store Connect)
# Usage: ./scripts/build_ios.sh [--skip-clean] [--debug] [--simulator] [--upload] [--archive-only] [--skip-sentry-upload] [--hermes-environment=off|production]
#   --archive-only  Export a Store package using installed signing profiles only.
#                   No provisioning updates, ASC credentials or Store upload.
#                   Required Sentry symbol upload is retained.
#   --skip-clean  Skip cleaning build folder
#   --debug       Build debug instead of release
#   --guest-admission=true|false  Opt in to Guest admission (default: false).
#   --simulator   Build for simulator (debug only)
#   --upload      After successful release build, upload IPA to App Store
#                 Connect (TestFlight). Requires scripts/.appstoreconnect
#                 with ASC_KEY_ID and ASC_ISSUER_ID, and the .p8 key at
#                 ~/.appstoreconnect/private_keys/AuthKey_<KEY_ID>.p8

set -euo pipefail

# Native Apple toolchain steps never need the Sentry auth token, and Xcode's
# shell-script-phase environment reporting copies the inherited environment
# into verbose build logs and DerivedData task-cache metadata. Every Flutter,
# xcodebuild, xcrun and codesign invocation therefore runs with
# SENTRY_AUTH_TOKEN removed from the child environment, and the token is
# loaded only inside the subshell that performs the required Sentry uploads.

SKIP_CLEAN=false
DEBUG_BUILD=false
SIMULATOR=false
UPLOAD=false
ARCHIVE_ONLY=false
SKIP_SENTRY_UPLOAD=false
HERMES_ENVIRONMENT=off
HERMES_ENVIRONMENT_SET=false
GUEST_ADMISSION_ARGS=()
GUEST_ADMISSION_SET=false

for arg in "$@"; do
  case $arg in
    --skip-clean) SKIP_CLEAN=true ;;
    --debug) DEBUG_BUILD=true ;;
    --simulator) SIMULATOR=true; DEBUG_BUILD=true ;;
    --upload) UPLOAD=true ;;
    --archive-only) ARCHIVE_ONLY=true ;;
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

if [ "$DEBUG_BUILD" = true ] && [ "$UPLOAD" = true ]; then
  echo "ERROR: Debug/simulator builds cannot upload Store packages." >&2
  exit 1
fi

if [ "$ARCHIVE_ONLY" = true ] && { [ "$DEBUG_BUILD" = true ] || [ "$UPLOAD" = true ] || [ "$SKIP_SENTRY_UPLOAD" = true ]; }; then
  echo "ERROR: --archive-only cannot combine with debug, simulator, upload or skipping Sentry." >&2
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
echo " UnboundChat iOS Build v${VERSION}+${BUILD_NUMBER}"
echo "========================================"
echo ""

# ─── Clean ──────────────────────────────────────────────────────────
if [ "$SKIP_CLEAN" = false ]; then
  echo "Cleaning iOS build artifacts..."
  rm -rf build/ios/archive
  rm -rf build/ios/ipa
  echo "  Done."
  echo ""
fi

# ─── Symbol Directory ──────────────────────────────────────────────
SYMBOL_DIR="$PROJECT_ROOT/build/symbols/ios"
OBFUSCATION_MAP="$SYMBOL_DIR/obfuscation.map.json"
if [ "$DEBUG_BUILD" = false ]; then
  # Flutter does not track the obfuscation map as an AOT output. A cached
  # snapshot can skip writing it after the symbol directory is cleared.
  rm -rf .dart_tool/flutter_build build/ios/iphoneos build/ios/archive "$SYMBOL_DIR"
fi
mkdir -p "$SYMBOL_DIR"

# ─── Build ──────────────────────────────────────────────────────────
if [ "$SIMULATOR" = true ]; then
  echo "Building iOS debug (simulator)..."
  env -u SENTRY_AUTH_TOKEN flutter build ios --debug --simulator "${HERMES_ARGS[@]}"
  echo ""
  echo "========================================"
  echo " iOS simulator build complete!"
  echo "========================================"
  echo "  Run with: flutter run -d <simulator-id>"
  exit 0
fi

if [ "$DEBUG_BUILD" = true ]; then
  echo "Building iOS debug..."
  env -u SENTRY_AUTH_TOKEN flutter build ios --debug \
    --no-codesign "${HERMES_ARGS[@]}"
  echo ""
  echo "========================================"
  echo " iOS debug build complete!"
  echo "========================================"
  echo "  Output: build/ios/iphoneos/Runner.app"
  exit 0
fi

# Release build
echo "Building iOS release..."

# Build Flutter assets without signing, then archive/export through Xcode.
# Archive-only uses the manually selected installed Store profiles. Existing
# release/upload behavior authorizes provisioning with the ASC API key.
SIGNING_ARGS=()
if [ "$ARCHIVE_ONLY" = false ]; then
  ASC_CONFIG="$PROJECT_ROOT/scripts/.appstoreconnect"
  if [ ! -f "$ASC_CONFIG" ]; then
    echo ""
    echo "ERROR: Release build requires $ASC_CONFIG"
    echo "       Copy scripts/.appstoreconnect.template and fill it in."
    exit 1
  fi
  # shellcheck disable=SC1090
  source "$ASC_CONFIG"
  if [ -z "${ASC_KEY_ID:-}" ] || [ -z "${ASC_ISSUER_ID:-}" ]; then
    echo ""
    echo "ERROR: ASC_KEY_ID or ASC_ISSUER_ID not set in $ASC_CONFIG"
    exit 1
  fi
  P8_PATH="$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8"
  if [ ! -f "$P8_PATH" ]; then
    echo ""
    echo "ERROR: API key file not found at $P8_PATH"
    echo "       Download from https://appstoreconnect.apple.com/access/integrations/api"
    exit 1
  fi
  SIGNING_ARGS=(-allowProvisioningUpdates
    -authenticationKeyPath "$P8_PATH"
    -authenticationKeyID "$ASC_KEY_ID"
    -authenticationKeyIssuerID "$ASC_ISSUER_ID")
fi

if [ ! -f "ios/ExportOptions.plist" ]; then
  echo ""
  echo "ERROR: ios/ExportOptions.plist is missing."
  exit 1
fi

# Step 1: Build Flutter assets and Runner.app (no codesigning here)
echo "  → Step 1/3: flutter build ios --release --no-codesign"
env -u SENTRY_AUTH_TOKEN flutter build ios --release \
  --obfuscate \
  --split-debug-info="$SYMBOL_DIR" \
  --extra-gen-snapshot-options=--save-obfuscation-map="$OBFUSCATION_MAP" \
  --no-codesign "${HERMES_ARGS[@]}"

if [ ! -f "$OBFUSCATION_MAP" ]; then
  echo "ERROR: Obfuscation map not found at $OBFUSCATION_MAP"
  exit 1
fi

# Step 2: Archive with the selected signing mode
ARCHIVE_PATH="$PROJECT_ROOT/build/ios/archive/Runner.xcarchive"
if [ "$ARCHIVE_ONLY" = true ]; then rm -rf "$ARCHIVE_PATH"; fi
mkdir -p "$(dirname "$ARCHIVE_PATH")"
echo ""
echo "  → Step 2/3: xcodebuild archive (configured Store signing)"
# Note: CODE_SIGN_IDENTITY = "Apple Distribution" is set on the Runner
# target's Release config in ios/Runner.xcodeproj/project.pbxproj.
# Without it, Flutter's default uses "Apple Development" which makes
# xcodebuild request a Development profile (requires registered devices).
# We can't override here on the command line because the override would
# leak to all Pods targets (which use Development signing or none).
env -u SENTRY_AUTH_TOKEN xcodebuild archive \
  -workspace ios/Runner.xcworkspace \
  -scheme Runner \
  -configuration Release \
  -archivePath "$ARCHIVE_PATH" \
  -destination "generic/platform=iOS" \
  ${SIGNING_ARGS[@]+"${SIGNING_ARGS[@]}"}

if [ "$ARCHIVE_ONLY" = true ]; then
  if ! ls "$SYMBOL_DIR"/*.symbols >/dev/null 2>&1 ||
      [ ! -s "$OBFUSCATION_MAP" ] ||
      [ ! -d "$ARCHIVE_PATH/dSYMs" ] ||
      [ -z "$(ls -A "$ARCHIVE_PATH/dSYMs")" ]; then
    echo "ERROR: Archive is missing required fresh symbols or dSYMs." >&2
    exit 1
  fi
  rm -rf build/ios/ipa
fi

# Step 3: Export IPA from archive
mkdir -p build/ios/ipa
echo ""
echo "  → Step 3/3: xcodebuild -exportArchive (creating .ipa)"
env -u SENTRY_AUTH_TOKEN xcodebuild -exportArchive \
  -archivePath "$ARCHIVE_PATH" \
  -exportOptionsPlist ios/ExportOptions.plist \
  -exportPath build/ios/ipa \
  ${SIGNING_ARGS[@]+"${SIGNING_ARGS[@]}"}

if [ "$ARCHIVE_ONLY" = true ] && ! ls build/ios/ipa/*.ipa >/dev/null 2>&1; then
  echo "ERROR: No fresh IPA produced." >&2
  exit 1
fi

# ─── Archive Release Artifacts ──────────────────────────────────────
RELEASE_DIR="${UNBOUND_RELEASE_OUTPUT_ROOT:-$PROJECT_ROOT/releases}/v${VERSION}/ios"
mkdir -p "$RELEASE_DIR"

if [ -d "build/ios/ipa" ] && ls build/ios/ipa/*.ipa 1>/dev/null 2>&1; then
  cp build/ios/ipa/*.ipa "$RELEASE_DIR/UnboundChat-${VERSION}.ipa"
  echo "  IPA copied to: $RELEASE_DIR/UnboundChat-${VERSION}.ipa"
fi

# Copy symbols
if [ -d "$SYMBOL_DIR" ] && [ "$(ls -A "$SYMBOL_DIR")" ]; then
  mkdir -p "$RELEASE_DIR/symbols"
  cp -r "$SYMBOL_DIR"/* "$RELEASE_DIR/symbols/"
  echo "  Symbols copied to: $RELEASE_DIR/symbols/"
fi

if [ "$ARCHIVE_ONLY" = true ]; then
  cp -R "$ARCHIVE_PATH/dSYMs" "$RELEASE_DIR/"
fi

# ─── Sentry Upload ─────────────────────────────────────────────────
if [ "$SKIP_SENTRY_UPLOAD" = true ]; then
  echo ""
  echo "  Sentry: symbol upload skipped by --skip-sentry-upload"
else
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

    DSYM_DIR="$ARCHIVE_PATH/dSYMs"
    if [ -d "$DSYM_DIR" ] && [ "$(ls -A "$DSYM_DIR")" ]; then
      "$SENTRY_CLI" ${SENTRY_GLOBAL_ARGS[@]+"${SENTRY_GLOBAL_ARGS[@]}"} debug-files upload \
        --org "${SENTRY_ORG:-}" \
        --project "${SENTRY_PROJECT:-}" \
        "$DSYM_DIR"
    fi
  )
fi

# ─── Upload to App Store Connect (TestFlight) ──────────────────────
if [ "$UPLOAD" = true ]; then
  ASC_CONFIG="$PROJECT_ROOT/scripts/.appstoreconnect"
  if [ ! -f "$ASC_CONFIG" ]; then
    echo ""
    echo "ERROR: --upload requested but $ASC_CONFIG is missing."
    echo "       Copy scripts/.appstoreconnect.template and fill it in."
    exit 1
  fi
  # shellcheck disable=SC1090
  source "$ASC_CONFIG"
  if [ -z "${ASC_KEY_ID:-}" ] || [ -z "${ASC_ISSUER_ID:-}" ]; then
    echo ""
    echo "ERROR: ASC_KEY_ID or ASC_ISSUER_ID not set in $ASC_CONFIG"
    exit 1
  fi
  P8_PATH="$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8"
  if [ ! -f "$P8_PATH" ]; then
    echo ""
    echo "ERROR: API key file not found at $P8_PATH"
    echo "       Download from https://appstoreconnect.apple.com/access/integrations/api"
    exit 1
  fi

  IPA_TO_UPLOAD=""
  if ls build/ios/ipa/*.ipa 1>/dev/null 2>&1; then
    IPA_TO_UPLOAD=$(ls build/ios/ipa/*.ipa | head -1)
  fi
  if [ -z "$IPA_TO_UPLOAD" ]; then
    echo ""
    echo "ERROR: No IPA found in build/ios/ipa/ to upload."
    exit 1
  fi

  echo ""
  echo "========================================"
  echo " Uploading to App Store Connect..."
  echo "========================================"
  echo "  IPA: $IPA_TO_UPLOAD"
  echo "  Key ID: $ASC_KEY_ID"
  echo ""

  env -u SENTRY_AUTH_TOKEN xcrun altool --upload-app \
    --type ios \
    --file "$IPA_TO_UPLOAD" \
    --apiKey "$ASC_KEY_ID" \
    --apiIssuer "$ASC_ISSUER_ID"

  echo ""
  echo "  Upload complete. Build will appear in App Store Connect"
  echo "  → TestFlight after Apple processing (typically 10–30 minutes)."
  echo "  Check status at: https://appstoreconnect.apple.com/apps"
fi

# ─── Summary ────────────────────────────────────────────────────────
echo ""
echo "========================================"
echo " iOS build complete!"
echo "========================================"
echo "  Version: ${VERSION}+${BUILD_NUMBER}"
echo "  Release dir: $RELEASE_DIR"
if [ -f "$RELEASE_DIR/UnboundChat-${VERSION}.ipa" ]; then
  SIZE=$(du -h "$RELEASE_DIR/UnboundChat-${VERSION}.ipa" | cut -f1)
  echo "  IPA size: $SIZE"
fi
echo ""
