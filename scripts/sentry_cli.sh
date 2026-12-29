#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Shared Sentry CLI helpers for macOS/Linux release builds.

load_sentry_config() {
  local project_root="$1"
  local config_path="$project_root/scripts/.sentryconfig"

  if [ ! -f "$config_path" ]; then
    echo "Sentry upload requires $config_path. Copy scripts/.sentryconfig.template and fill it in, or pass --skip-sentry-upload for intentional local-only builds." >&2
    return 1
  fi

  # shellcheck disable=SC1090
  source "$config_path"

  local missing=()
  [ -n "${SENTRY_ORG:-}" ] || missing+=("SENTRY_ORG")
  [ -n "${SENTRY_PROJECT:-}" ] || missing+=("SENTRY_PROJECT")
  [ -n "${SENTRY_AUTH_TOKEN:-}" ] || missing+=("SENTRY_AUTH_TOKEN")

  if [ "${#missing[@]}" -gt 0 ]; then
    echo "Sentry config is missing required value(s): ${missing[*]}" >&2
    return 1
  fi

  export SENTRY_AUTH_TOKEN
}

repo_sentry_cli() {
  local project_root="$1"

  # Prefer a system-installed sentry-cli (e.g. provisioned on CI via
  # `npm i -g @sentry/cli`). The sentry_dart_plugin bootstrap below is fragile
  # on fresh machines: `dart run sentry_dart_plugin` can leave a file that
  # passes the executable check but fails to exec (ENAMETOOLONG) because it is
  # not the real native binary. A real CLI on PATH avoids that entirely.
  local system_cli
  if system_cli="$(command -v sentry-cli 2>/dev/null)"; then
    printf '%s\n' "$system_cli"
    return 0
  fi

  local cli_path="$project_root/.dart_tool/pub/bin/sentry_dart_plugin/sentry-cli"

  if [ -x "$cli_path" ]; then
    printf '%s\n' "$cli_path"
    return 0
  fi

  echo "  Sentry: bootstrapping repo-local sentry-cli via sentry_dart_plugin..." >&2
  (
    cd "$project_root"
    dart pub get
    # The plugin downloads the pinned sentry-cli before validating upload
    # configuration. This command may exit non-zero when it has no upload config,
    # so the executable check below is the source of truth.
    dart run sentry_dart_plugin --help >/dev/null 2>&1 || true
  )

  if [ -x "$cli_path" ]; then
    printf '%s\n' "$cli_path"
    return 0
  fi

  echo "Could not provision repo-local sentry-cli at $cli_path" >&2
  return 1
}

# Bash 3.2 treats an empty array as unset under nounset. Callers must use
# ${SENTRY_GLOBAL_ARGS[@]+"${SENTRY_GLOBAL_ARGS[@]}"} so an absent option adds
# zero arguments, while configured URL values remain one quoted argument.
set_sentry_cli_global_args() {
  SENTRY_GLOBAL_ARGS=()
  if [ -n "${SENTRY_URL:-}" ]; then
    SENTRY_GLOBAL_ARGS=(--url "$SENTRY_URL")
  fi
}
