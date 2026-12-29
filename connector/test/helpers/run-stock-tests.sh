#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail

# Readers hold both pins while Bun and any Python descendants are alive.
if [[ -n "${RUNNER_TOOL_CACHE:-}" && "${UNBOUND_STOCK_READ_LOCKED:-0}" != 1 &&
      "${HERMES_STOCK_CACHE_ROOT:-}" == "$RUNNER_TOOL_CACHE/unboundchat/hermes-stock" &&
      "${HERMES_STOCK_NATIVE_CACHE_ROOT:-}" == "$RUNNER_TOOL_CACHE/unboundchat/hermes-stock-v0.22.5" ]]; then
  helper_repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
  export UNBOUND_STOCK_READ_LOCKED=1
  exec bash "$helper_repo/tool/ci/with_resources.sh" \
    --lock=hermes-native:shared --lock=hermes-pinned:shared -- bash "$0" "$@"
fi
# Preparation belongs to the preceding relay step. This step is strictly offline.
stock_fixture() {
  local prefix="$1" cache_root="$2" python upstream
  local python_name="${prefix}_PYTHON" upstream_name="${prefix}_UPSTREAM"
  upstream="${!upstream_name:-$cache_root/source}"
  python="${!python_name:-$cache_root/venv/bin/python}"
  if [[ ! -f "$upstream/hermes_cli/auth.py" ]]; then
    echo "Connector stock Hermes fixtures missing: $upstream_name must contain the prepared stock hermes_cli/auth.py." >&2
    exit 1
  fi
  if [[ ! -x "$python" ]]; then
    echo "Connector stock Hermes fixtures missing: $python_name must be an executable prepared stock Python runtime." >&2
    exit 1
  fi
  if [[ "$prefix" == UNBOUND_TEST_HERMES_NATIVE ]]; then
    local module
    for module in session_controls run_runtime run_bootstrap runtime_ownership run_api; do
      if [[ ! -f "$upstream/gateway/$module.py" ]]; then
        echo "Connector stock Hermes fixtures invalid: $upstream_name is missing native module gateway/$module.py." >&2
        exit 1
      fi
    done
  fi
  export "$python_name=$python" "$upstream_name=$upstream"
}
export UNBOUND_ALLOW_MISSING_HERMES_FIXTURES=0
stock_fixture UNBOUND_TEST_HERMES "${HERMES_STOCK_CACHE_ROOT:?Connector tests require HERMES_STOCK_CACHE_ROOT.}"
stock_fixture UNBOUND_TEST_HERMES_NATIVE "${HERMES_STOCK_NATIVE_CACHE_ROOT:?Connector tests require HERMES_STOCK_NATIVE_CACHE_ROOT.}"
# Bun's JUnit reporter can emit an empty <failure/> on older runner versions.
# Preserve raw stderr instead: the gate's bounded tail can lose the inline error
# after hundreds of later tests. The gate still owns the exec'd Bun process.
if [[ -n "${UNBOUND_CONNECTOR_TEST_REPORT_DIR:-}" ]]; then
  report_root="$UNBOUND_CONNECTOR_TEST_REPORT_DIR"
  mkdir -p "$report_root"
else
  mkdir -p ../build
  report_root="$(mktemp -d ../build/connector-tests.XXXXXX)"
fi
exec bun test "$@" 2> >(tee "$report_root/connector-tests.err" >&2)
