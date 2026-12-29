#!/bin/sh
# SPDX-License-Identifier: MIT
# Only the signed manifest can authorize a binary checksum.
set +x
set -eu
umask 077
version=0.1.0
bootstrap_version=$version
explicit_version=false
allow_downgrade=false
user_mode=false
dry_run=false
pair_code=
engine=
openclaw_url=
openclaw_token_file=
usage() { echo 'Usage: install.sh [--version X.Y.Z] [--user] [--allow-downgrade] [--dry-run] [--pair CODE] [--engine hermes|openclaw] [--openclaw-url ws://127.0.0.1:PORT] [--openclaw-token-file PATH]'; }
while [ "$#" -gt 0 ]; do
  case "$1" in
    --version) [ "$#" -ge 2 ] || { usage >&2; exit 2; }; version=$2; explicit_version=true; shift 2 ;;
    --pair) [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$pair_code" ] || { usage >&2; exit 2; }; pair_code=$2; shift 2 ;;
    --engine) [ "$#" -ge 2 ] && [ -z "$engine" ] || { usage >&2; exit 2; }; engine=$2; case "$engine" in hermes|openclaw) ;; *) usage >&2; exit 2 ;; esac; shift 2 ;;
    --openclaw-url) [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$openclaw_url" ] || { usage >&2; exit 2; }; case "$2" in --*) usage >&2; exit 2 ;; esac; openclaw_url=$2; shift 2 ;;
    --openclaw-token-file) [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$openclaw_token_file" ] || { usage >&2; exit 2; }; case "$2" in --*) usage >&2; exit 2 ;; esac; openclaw_token_file=$2; shift 2 ;;
    --user) user_mode=true; shift ;;
    --allow-downgrade) allow_downgrade=true; shift ;;
    --dry-run) dry_run=true; shift ;;
    --help|-h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
if [ "$allow_downgrade" = true ] && [ "$explicit_version" = false ]; then
  echo '--allow-downgrade needs --version.' >&2; exit 2
fi
updating=false
if [ "$user_mode" = true ]; then
  existing_binary="$HOME/.local/bin/unbound-connector"
  existing_config="$HOME/.config/unbound-connector/config.json"
  existing_unit="$HOME/.config/systemd/user/unbound-connector.service"
else
  existing_binary=/usr/local/bin/unbound-connector
  existing_config=/etc/unbound-connector/config.json
  existing_unit=/etc/systemd/system/unbound-connector.service
fi
if [ -f "$existing_binary" ] && [ -f "$existing_config" ] && [ -f "$existing_unit" ] && [ -z "$pair_code" ]; then
  updating=true
  if [ -n "$engine$openclaw_url$openclaw_token_file" ]; then
    echo 'Update keeps existing settings. Edit config separately.' >&2; exit 2
  fi
fi
# Discover presence only; the verified connector parses config/auth privately.
openclaw_config=${OPENCLAW_CONFIG_PATH:-${OPENCLAW_STATE_DIR:-$HOME/.openclaw}/openclaw.json}
if [ -z "$engine" ] && [ "$updating" = false ]; then
  found_hermes=false; found_openclaw=false
  if command -v hermes >/dev/null 2>&1; then found_hermes=true; fi
  if command -v openclaw >/dev/null 2>&1 || [ -f "$openclaw_config" ]; then found_openclaw=true; fi
  if [ "$found_hermes" = true ] && [ "$found_openclaw" = true ]; then
    echo 'Both Hermes and OpenClaw were found. Re-run with --engine hermes or --engine openclaw.' >&2; exit 2
  fi
  if [ "$found_openclaw" = true ]; then engine=openclaw; else engine=hermes; fi
fi
if [ "$engine" != openclaw ] && { [ -n "$openclaw_url" ] || [ -n "$openclaw_token_file" ]; }; then
  echo 'OpenClaw options need --engine openclaw.' >&2; exit 2
fi
if [ -n "$openclaw_url" ]; then
  # Refuse credentials/tickets before even printing a dry-run URL. Validate
  # literal loopback IPs with shell builtins; no DNS or host runtime required.
  case "$openclaw_url" in *'?'*|*'#'*|*'@'*|*[!][a-zA-Z0-9.:/_~-]*) echo 'Invalid loopback OpenClaw URL.' >&2; exit 2 ;; esac
  authority=${openclaw_url#ws://}; authority=${authority%%/*}
  case "$openclaw_url" in ws://127.*) host=${authority%:*}; port=${authority##*:}
    saved_ifs=$IFS; IFS=.; set -- $host; IFS=$saved_ifs
    [ "$#" -eq 4 ] && [ "$1" = 127 ] || { echo 'Invalid loopback OpenClaw URL.' >&2; exit 2; }
    for octet do
      case "$octet" in ''|*[!0-9]*|0[0-9]*) echo 'Invalid loopback OpenClaw URL.' >&2; exit 2 ;; esac
      [ "${#octet}" -le 3 ] && [ "$octet" -le 255 ] || { echo 'Invalid loopback OpenClaw URL.' >&2; exit 2; }
    done
    [ "$host" = 127.0.0.1 ] || { echo 'Use the Gateway loopback IP 127.0.0.1 or ::1.' >&2; exit 2; } ;;
    ws://\[::1\]:*) port=${authority##*:} ;;
    *) echo 'Invalid loopback OpenClaw URL.' >&2; exit 2 ;;
  esac
  case "$port" in ''|*[!0-9]*|0[0-9]*) echo 'Invalid OpenClaw port.' >&2; exit 2 ;; esac
  [ "${#port}" -le 5 ] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || { echo 'Invalid OpenClaw port.' >&2; exit 2; }
fi
# Match the release tool and route: exactly three canonical numeric parts.
case "$version" in ''|*[!0-9.]*) echo 'Invalid version.' >&2; exit 2 ;; esac
old_ifs=$IFS; IFS=.; set -- $version; IFS=$old_ifs
[ "$#" -eq 3 ] && [ "$version" = "$1.$2.$3" ] || { echo 'Invalid version.' >&2; exit 2; }
for part do
  case "$part" in ''|0[0-9]*) echo 'Invalid version.' >&2; exit 2 ;; esac
done
case "$(uname -s)" in Linux) platform=linux ;; *) echo 'This installer needs Linux/systemd.' >&2; exit 1 ;; esac
case "$(uname -m)" in x86_64|amd64) arch=x64 ;; aarch64|arm64) arch=arm64 ;; *) echo 'Unsupported CPU architecture.' >&2; exit 1 ;; esac
artifact="unbound-connector-$platform-$arch"
# Override for offline/local fixture checks. The public key is never overridable.
base=${CONNECTOR_RELEASE_BASE_URL:-https://unboundchat.net/connector}
case "$base" in
  https://*) protocols='=https' ;;
  file:///*) protocols='=file' ;;
  http://127.0.0.1:*|http://localhost:*) protocols='=http' ;;
  *) echo 'Release URL needs HTTPS (or an explicit local test fixture).' >&2; exit 1 ;;
esac
requested_version=$version
# Always bootstrap with the updater shipped alongside this trusted installer.
# An explicitly selected older binary may predate the update command entirely.
if [ "$updating" = true ]; then version=$bootstrap_version; fi
release="${base%/}/v$version"
if [ "$user_mode" = true ]; then
  destination="$HOME/.local/bin"; mode=--user
  connector_config="$HOME/.config/unbound-connector/config.json"
else
  destination=/usr/local/bin; mode=--system
  connector_config=/etc/unbound-connector/config.json
fi
if [ "$dry_run" = true ]; then
  if [ "$updating" = true ]; then echo 'DRY RUN: verified update, restart, health check and automatic rollback; keep pairing.'; fi
  printf 'DRY RUN: Engine: %s\n' "$engine"
  if [ "$engine" = openclaw ]; then
    echo 'DRY RUN: Gateway URL from --openclaw-url, else config gateway.port, else ws://127.0.0.1:18789.'
    echo 'DRY RUN: read auth privately into connector openclaw.env (0600); systemd loads EnvironmentFile.'
  fi
  printf 'DRY RUN: download %s/manifest.json and manifest.json.sig\n' "$release"
  printf 'DRY RUN: verify Ed25519 signature, version, then SHA256 of %s/%s\n' "$release" "$artifact"
  printf 'DRY RUN: install mode 0755 to %s/unbound-connector\n' "$destination"
  printf 'DRY RUN: run "%s/unbound-connector" install %s\n' "$destination" "$mode"
  if [ -n "$pair_code" ]; then echo 'DRY RUN: configure manual pairing with private boot input.'; fi
  echo 'DRY RUN: no downloads, verification, file changes or service starts performed.'
  printf 'DRY RUN: Installed Unbound Connector %s.\n' "$version"
  exit 0
fi
command -v openssl >/dev/null 2>&1 || { echo 'Install OpenSSL with Ed25519 pkeyutl -rawin support first. Nothing installed.' >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo 'Install curl first.' >&2; exit 1; }
command -v awk >/dev/null 2>&1 || { echo 'Install awk first.' >&2; exit 1; }
if ! openssl pkeyutl -help 2>&1 | awk '/-rawin/ { found=1 } END { exit !found }'; then
  echo 'OpenSSL pkeyutl -rawin support is missing. Install OpenSSL 3.x. Nothing installed.' >&2; exit 1
fi
if [ "$user_mode" = false ] && [ "$(id -u)" -ne 0 ]; then
  echo 'System install needs root. Run this script with sudo, or use --user.' >&2; exit 1
fi
if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
  echo 'Install sha256sum or shasum first.' >&2; exit 1
fi
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
trap 'exit 1' HUP INT TERM
cat > "$tmp/public.pem" <<'CONNECTOR_PUBLIC_KEY'
@CONNECTOR_RELEASE_PUBLIC_KEY@
CONNECTOR_PUBLIC_KEY
if ! openssl pkey -pubin -in "$tmp/public.pem" -noout >/dev/null 2>&1; then
  echo 'Release public key is not set or is invalid. Nothing installed.' >&2; exit 1
fi
fetch() {
  echo '{"code":"connector_install_download_started"}'
  curl --fail --silent --location --proto "$protocols" --proto-redir '=https' \
    --connect-timeout 15 --max-time 600 "$release/$1" --output "$tmp/$1" || {
      echo '{"code":"connector_install_download_failed","errorCode":"install_download_failed"}' >&2
      echo 'Release download failed. Nothing installed.' >&2; exit 1
    }
  echo '{"code":"connector_install_download_ok"}'
}
fetch manifest.json
fetch manifest.json.sig
echo '{"code":"connector_install_verify_started"}'
if ! openssl pkeyutl -verify -pubin -rawin -inkey "$tmp/public.pem" \
  -in "$tmp/manifest.json" -sigfile "$tmp/manifest.json.sig" >/dev/null 2>&1; then
  echo '{"code":"connector_install_verify_failed","errorCode":"install_signature_invalid"}' >&2
  echo 'Release signature verification failed. Nothing installed.' >&2; exit 1
fi
# A strict, canonical JSON layout avoids requiring jq or Python on the host.
# No metadata is read until the signature above has passed.
manifest_version=$(awk -F '"' 'NR == 2 && /^  "version": "[0-9.]+",$/ { print $4 }' "$tmp/manifest.json")
[ "$manifest_version" = "$version" ] || { echo '{"code":"connector_install_verify_failed","errorCode":"install_manifest_version_mismatch"}' >&2; echo 'Release manifest version mismatch. Nothing installed.' >&2; exit 1; }
if ! awk -v name="$artifact" '
  NR == 1 { if ($0 != "{") exit 1; next }
  NR == 2 { if ($0 !~ /^  "version": "[0-9.]+",$/) exit 1; next }
  NR == 3 { if ($0 !~ /^  "hermesMinVersion": "[0-9]+\.[0-9]+\.[0-9]+",$/) exit 1; next }
  NR == 4 { if ($0 !~ /^  "createdAt": "[0-9TZ:.-]+",$/) exit 1; next }
  NR == 5 { if ($0 != "  \"artifacts\": [") exit 1; next }
  NR == 6 || NR == 7 {
    if ($0 !~ /^    \{"name":"unbound-connector-linux-(x64|arm64)","sha256":"[0-9a-f]+","size":[1-9][0-9]*\},?$/) exit 1
    split($0, fields, "\"")
    if (length(fields[8]) != 64) exit 1
    if (NR == 6 && (fields[4] != "unbound-connector-linux-x64" || $0 !~ /,$/)) exit 1
    if (NR == 7 && (fields[4] != "unbound-connector-linux-arm64" || $0 ~ /,$/)) exit 1
    if (fields[4] == name) { hash=fields[8]; size=$0; sub(/^.*"size":/, "", size); sub(/\},?$/, "", size) }
    next
  }
  NR == 8 { if ($0 != "  ]") exit 1; next }
  NR == 9 { if ($0 != "}") exit 1; next }
  { exit 1 }
  END { if (NR != 9 || hash == "") exit 1; print hash, size }
' "$tmp/manifest.json" > "$tmp/expected"; then
  echo '{"code":"connector_install_verify_failed","errorCode":"install_manifest_invalid"}' >&2
  echo 'Invalid release manifest. Nothing installed.' >&2; exit 1
fi
read -r expected expected_size < "$tmp/expected"
fetch "$artifact"
if command -v sha256sum >/dev/null 2>&1; then
  actual=$(sha256sum "$tmp/$artifact" | awk '{print $1}')
else
  actual=$(shasum -a 256 "$tmp/$artifact" | awk '{print $1}')
fi
[ "$actual" = "$expected" ] || { echo '{"code":"connector_install_verify_failed","errorCode":"install_checksum_invalid"}' >&2; echo 'Checksum mismatch. Nothing installed.' >&2; exit 1; }
actual_size=$(wc -c < "$tmp/$artifact" | awk '{print $1}')
[ "$actual_size" = "$expected_size" ] || { echo '{"code":"connector_install_verify_failed","errorCode":"install_size_invalid"}' >&2; echo 'Binary size mismatch. Nothing installed.' >&2; exit 1; }
echo '{"code":"connector_install_verify_ok"}'
chmod 0755 "$tmp/$artifact"
if [ "$updating" = true ]; then
  # The downloaded candidate was authenticated by this installer's immutable
  # pin. Bootstrap the same public trust anchor for pre-updater installations.
  # Never replace an existing pin or fetch an unsigned public key.
  pin="$destination/unbound-connector.release-public.pem"
  if [ -e "$pin" ] || [ -L "$pin" ]; then
    if [ "$(cat "$tmp/public.pem")" != "$(cat "$pin")" ]; then
      echo '{"code":"connector_update_verify_failed","errorCode":"update_pin_mismatch"}' >&2
      echo 'Installed release key differs. Review the signing-key rotation before updating.' >&2; exit 1
    fi
  else
    (set -C; cat "$tmp/public.pem" > "$pin") || { echo '{"code":"connector_update_preflight_failed","errorCode":"update_pin_write_failed"}' >&2; echo 'Cannot preserve the release public key.' >&2; exit 1; }
    chmod 0644 "$pin"
  fi
  set -- update "$mode" --config "$connector_config"
  if [ "$explicit_version" = true ]; then set -- "$@" --version "$requested_version"; fi
  if [ "$allow_downgrade" = true ]; then set -- "$@" --allow-downgrade; fi
  "$tmp/$artifact" "$@"
  exit $?
fi
set -- install "$mode"
if [ "$engine" = openclaw ]; then
  set -- "$@" --engine openclaw
  if [ -n "$openclaw_url" ]; then set -- "$@" --openclaw-url "$openclaw_url"; fi
  if [ -n "$openclaw_token_file" ]; then set -- "$@" --openclaw-token-file "$openclaw_token_file"; fi
fi
if [ -n "$pair_code" ]; then set -- "$@" --code "$pair_code"; fi
# --check and transactional self-publication first shipped after 0.2.19.
# The version above is authenticated by the signed manifest, never inferred
# from parser failures (which could also indicate a real unsafe install).
supports_check=$(awk -F. '{ print ($1 > 0 || $2 > 2 || ($2 == 2 && $3 > 19)) ? "yes" : "no" }' <<EOF
$version
EOF
)
if [ "$supports_check" = yes ]; then
  "$tmp/$artifact" "$@" --check
  CONNECTOR_INSTALL_TARGET="$destination/unbound-connector" "$tmp/$artifact" "$@" || {
    echo 'Service install failed. Previous executable was preserved or restored; inspect systemd before retrying.' >&2; exit 1
  }
else
  # Preserve the original bootstrap path for authenticated older releases.
  mkdir -p "$destination"
  install -m 0755 "$tmp/$artifact" "$destination/unbound-connector"
  "$destination/unbound-connector" "$@"
fi
install -m 0644 "$tmp/public.pem" "$destination/unbound-connector.release-public.pem"
# New stages use the same UTC instant for manifest.createdAt and pointer.issuedAt.
# Explicit/legacy installs establish their floor from authenticated release
# metadata; reinstalling pairing must never lower an existing update floor.
floor="$destination/unbound-connector.release-latest.json"
if [ ! -e "$floor" ] && [ ! -L "$floor" ]; then
  issued_at=$(awk 'NR == 4 { split($0, fields, "\""); print fields[4] }' "$tmp/manifest.json")
  (set -C; printf '{"version":"%s","issuedAt":"%s"}\n' "$version" "$issued_at" > "$floor")
  chmod 0644 "$floor"
fi
printf 'Installed %s/unbound-connector (Ed25519 signature and SHA256 verified).\n' "$destination"
pair_code_installed=false
if [ -n "$pair_code" ]; then pair_code_installed=true; fi
pair_code=

# Approve only the app-reserved binding identified by the local owner CLI.
# Other pending bindings and unvalidated IDs never authorize an approval.
if [ "$engine" = openclaw ] && [ "$pair_code_installed" = true ]; then
  approval_id=
  deadline=$(( $(date +%s) + 20 ))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if "$destination/unbound-connector" status --config "$connector_config" > "$tmp/status" 2>/dev/null; then
      approval_id=$(awk '
        /^OpenClaw install approval: openclaw devices approve [0-9A-Za-z_-]+$/ {
          if (length($7) <= 128) { count++; id=$7 }
        }
        END { if (count == 1) print id }
      ' "$tmp/status")
      if [ -n "$approval_id" ]; then break; fi
    fi
    sleep 1
  done
  if [ -n "$approval_id" ]; then
    if command -v openclaw >/dev/null 2>&1 && openclaw devices approve "$approval_id" < /dev/null > /dev/null 2>&1; then
      echo 'Approved this connector in OpenClaw.'
    else
      printf 'Run: openclaw devices approve %s\n' "$approval_id"
      echo 'The app shows this command too.'
    fi
  else
    echo 'No unique pending request was reported for this connector. Run unbound-connector status for its exact approval command; the app shows it too.'
  fi
fi

printf 'Installed Unbound Connector %s.\n' "$version"
