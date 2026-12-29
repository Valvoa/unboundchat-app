#!/usr/bin/env bash
# SPDX-License-Identifier: MIT

# These functions can be sourced by the ownership regressions without launching
# Wrangler, preparing the shared cache, or changing the caller's shell options.
stock_test_root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

stock_remove_tree() {
  if [[ -z "${1:-}" || -z "${2:-}" ]]; then
    echo "stock_remove_refused: empty path or containment root" >&2
    return 1
  fi
  python3 -B "$stock_test_root/stock-snapshot.py" remove "$1" --within "$2"
}

stock_init_run() {
  run_root="$(mktemp -d "$stock_tmp_root/unboundchat-hermes-stock.XXXXXX")"
  state_root="$run_root/state"
  relay_log="$run_root/relay.log"
  mkdir -p "$state_root"
  : >"$relay_log"
  chmod 600 "$relay_log"
  stock_instance_id="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
  (umask 077; printf '%s\n' "$stock_instance_id" >"$run_root/.stock-instance")
}

stock_retain_failure() {
  STOCK_FAILURE_INSTANCE="$stock_instance_id" python3 -c '
import json, os, pathlib, re, stat, sys
sys.path.insert(0, sys.argv[7])
from failure_artifacts import private_failure_directory

artifact = None
try:
    parent, root, log = map(pathlib.Path, sys.argv[1:4])
    status = int(sys.argv[4])
    parent = parent.resolve(strict=True)
    root_stat = root.lstat()
    if (root.is_symlink() or root.resolve(strict=True) != root or root.parent != parent
            or not root.name.startswith("unboundchat-hermes-stock.")
            or not stat.S_ISDIR(root_stat.st_mode) or root_stat.st_uid != os.getuid()
            or stat.S_IMODE(root_stat.st_mode) != 0o700 or not 1 <= status <= 255):
        raise ValueError("owned_root_refused")
    identity = os.environ["STOCK_FAILURE_INSTANCE"]
    if re.fullmatch(r"[0-9a-f]{64}", identity) is None:
        raise ValueError("owned_identity_refused")
    marker = root / ".stock-instance"
    for path in (marker, log):
        metadata = path.lstat()
        if (path.is_symlink() or path.parent != root or path.resolve(strict=True) != path
                or not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != os.getuid()
                or stat.S_IMODE(metadata.st_mode) != 0o600):
            raise ValueError("owned_file_refused")
    if log.name != "relay.log" or marker.read_bytes() != (identity + "\n").encode():
        raise ValueError("owned_instance_refused")
    descriptor = os.open(log, os.O_RDONLY | os.O_NOFOLLOW)
    try:
        before = os.fstat(descriptor)
        if (before.st_dev, before.st_ino) != (log.lstat().st_dev, log.lstat().st_ino):
            raise ValueError("owned_log_changed")
        limit = 256 * 1024
        os.lseek(descriptor, max(0, before.st_size - limit), os.SEEK_SET)
        tail = os.read(descriptor, limit)
        after = os.fstat(descriptor)
        if before.st_size != after.st_size or len(tail) != min(before.st_size, limit):
            raise ValueError("owned_log_incomplete")
    finally:
        os.close(descriptor)
    artifact = private_failure_directory(parent, root, "unboundchat-hermes-stock-failure.")
    waited = sys.argv[5] == "true"
    wait_status = int(sys.argv[6]) if waited else None
    metadata = {"qualification": "stock_failure_log", "originalExitCode": status,
                "originalBytes": before.st_size, "retainedBytes": len(tail),
                "truncated": before.st_size > limit, "ownedInstanceVerified": True,
                "relayWaitAttempted": waited, "relayWaitStatus": wait_status,
                "nativeOwnerRetirementClaim": False}
    for name, data in (("relay-tail.log", tail), ("metadata.json", (json.dumps(metadata, indent=2) + "\n").encode())):
        output = os.open(artifact / name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(output, "wb") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
    print(json.dumps({"qualification": "stock_failure_log_retention", "retained": True,
                      "artifactBasename": artifact.name}), file=sys.stderr)
except (OSError, ValueError, KeyError) as error:
    print(json.dumps({"qualification": "stock_failure_log_retention", "retained": False,
                      "failureCategory": type(error).__name__}), file=sys.stderr)
    sys.exit(1)
' "$stock_tmp_root" "$run_root" "$relay_log" "$1" "${2:-false}" "${3:-}" "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../tool/ci" && pwd)"
}

stock_cleanup() {
  local original_status="${1:-0}"
  local relay_waited=false relay_wait_status=""
  if [[ -n "${relay_pid:-}" ]]; then
    kill "$relay_pid" 2>/dev/null || true
    relay_waited=true
    if wait "$relay_pid" 2>/dev/null; then relay_wait_status=0; else relay_wait_status=$?; fi
    relay_pid=""
  fi
  if [[ -n "${run_root:-}" && "$run_root" == "$stock_tmp_root"/unboundchat-hermes-stock.* ]]; then
    if [[ "$original_status" != 0 ]] && ! stock_retain_failure "$original_status" "$relay_waited" "$relay_wait_status"; then
      # Keep the root on UNKNOWN; never replace the original failure with success.
      return "$original_status"
    fi
    local cleanup_status=0
    stock_remove_tree "$run_root" "$stock_tmp_root" || cleanup_status=$?
    if [[ "$cleanup_status" != 0 ]]; then
      echo "stock_cleanup_failed: run tree" >&2
      if [[ "$original_status" == 0 ]]; then original_status="$cleanup_status"; fi
    fi
  fi
  return "$original_status"
}

stock_readiness_failed() {
  echo "$1" >&2
  cat "$relay_log" >&2
  return 1
}

stock_health_matches() {
  # Neither the instance ID nor the response is logged or sent in the request.
  # Reject duplicate keys, extra fields, non-JSON content, and non-200 status.
  python3 -c '
import json, re, sys

def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate key")
        result[key] = value
    return result

try:
    raw = sys.stdin.read(4097)
    body, status, content_type = raw.rsplit("\n", 2)
    value = json.loads(body, object_pairs_hook=unique_object)
    valid = (
        len(raw) <= 4096
        and status == "200"
        and content_type == "application/json"
        and re.fullmatch(r"[0-9a-f]{64}", sys.argv[1]) is not None
        and type(value) is dict
        and set(value) == {"ready", "instanceId"}
        and value["ready"] is True
        and value["instanceId"] == sys.argv[1]
    )
except (ValueError, TypeError, RecursionError, UnicodeError):
    valid = False
sys.exit(0 if valid else 1)
' "$stock_instance_id"
}

stock_wait_ready() (
  set -o pipefail
  local attempt matched
  local attempts="${1:-30}"
  for ((attempt = 1; attempt <= attempts; attempt++)); do
    if ! kill -0 "$relay_pid" 2>/dev/null; then
      stock_readiness_failed "Stock relay exited before readiness."
      return 1
    fi
    if [[ -z "$base_url" ]]; then
      if base_url="$(stock_read_endpoint)"; then
        printf '%s\n' "$base_url" >"$run_root/endpoint"
      else
        sleep 1
        continue
      fi
    fi
    matched=false
    if curl --connect-timeout 1 --max-time 2 --max-filesize 4096 \
      --fail --silent --noproxy '*' \
      --write-out '\n%{http_code}\n%{content_type}' \
      "$base_url/__stock/health" | stock_health_matches; then
      matched=true
    fi
    # The child may have exited while curl or the JSON parser was running.
    if ! kill -0 "$relay_pid" 2>/dev/null; then
      stock_readiness_failed "Stock relay exited during readiness."
      return 1
    fi
    if [[ "$matched" == true ]]; then
      return 0
    fi
    if ((attempt < attempts)); then
      sleep 1
    fi
  done
  stock_readiness_failed "Stock relay did not prove this run's readiness."
)

stock_choose_port() {
  # The actual server owns the OS-selected socket until cleanup.
  relay_port="${HERMES_STOCK_PORT:-0}"
  base_url=""
}

stock_read_endpoint() {
  # Wrangler publishes the actual listener after binding, including port zero.
  python3 - "$relay_log" <<'PY_ENDPOINT'
import pathlib, re, sys
text = pathlib.Path(sys.argv[1]).read_text(errors="replace")
ports = re.findall(r"Ready on http://127\.0\.0\.1:([0-9]+)", text)
if not ports or not 1 <= int(ports[-1]) <= 65535:
    sys.exit(1)
print("http://127.0.0.1:" + ports[-1])
PY_ENDPOINT
}

# Export the vetted graph, including stock's deliberate dependency overrides.
# --frozen must never repair or replace a pinned release's lockfile.
stock_latest_requirements() {
  local requirements="$cache_root/requirements.txt" lock_hash
  if [[ "${UNBOUND_STOCK_CACHE_READ_ONLY:-0}" == 1 ]]; then
    requirements="$run_root/requirements.txt"
  fi
  if ! command -v uv >/dev/null; then
    echo "Stock preparation requires uv on PATH (lock-based installation)." >&2
    return 1
  fi
  if [[ ! -f "$source_root/uv.lock" ]]; then
    echo "Stock preparation refused: pinned uv.lock is absent." >&2
    return 1
  fi
  lock_hash="$(sha256sum "$source_root/uv.lock")"
  if ! uv export --frozen --no-dev --no-hashes --no-emit-project \
      --project "$source_root" > "$requirements.pending"; then
    rm -f "$requirements.pending"
    echo "Stock preparation refused: frozen uv.lock export failed." >&2
    return 1
  fi
  if [[ "$(sha256sum "$source_root/uv.lock")" != "$lock_hash" ]]; then
    rm -f "$requirements.pending"
    echo "Stock preparation refused: pinned uv.lock changed during export." >&2
    return 1
  fi
  mv "$requirements.pending" "$requirements"
  printf '%s\n' "$requirements"
}

stock_check_dependencies() {
  local report status
  if report="$(uv pip check --python "$1" 2>&1)"; then
    return 0
  else
    status=$?
  fi
  # uv venv does not seed pip. Use stock's uv report format and parser instead.
  [[ "$status" == 1 ]] || { printf '%s\n' "$report" >&2; return 1; }
  python3 - "$source_root" "$report" <<'PY_CHECK'
import importlib.util, pathlib, re, sys, tomllib
sys.dont_write_bytecode = True
root, report = pathlib.Path(sys.argv[1]), sys.argv[2]
normalize = lambda name: re.sub(r"[-_.]+", "-", name).lower()
with (root / "pyproject.toml").open("rb") as handle:
    overrides = tomllib.load(handle).get("tool", {}).get("uv", {}).get("override-dependencies", [])
allowed = set()
for requirement in overrides:
    match = re.match(r"^([A-Za-z0-9][A-Za-z0-9._-]*)", requirement)
    if match is None:
        raise ValueError("invalid stock override requirement")
    allowed.add(normalize(match[1]))
with (root / "uv.lock").open("rb") as handle:
    lock = tomllib.load(handle)
versions = {}
for package in lock.get("package", []):
    versions.setdefault(normalize(package["name"]), set()).add(package.get("version"))
lines = [line.strip() for line in report.splitlines()]
mismatches = [line for line in lines if line.startswith("The package ")]
total = re.search(r"^Found (\d+) incompatibilit(?:y|ies)$", report, re.MULTILINE)
valid = bool(mismatches and total and int(total[1]) == len(mismatches))
for line in mismatches:
    match = re.fullmatch(r"The package `[^`]+` requires `([A-Za-z0-9][A-Za-z0-9._-]*)[^`]*`, but `([^`]+)` is installed", line)
    valid = valid and bool(match and normalize(match[1]) in allowed
                           and match[2] in versions.get(normalize(match[1]), set()))
# Reject truncated/unknown diagnostics rather than accepting a partial report.
for line in lines:
    valid = valid and bool(not line or line in mismatches or re.fullmatch(
        r"Using Python .+ environment at: .+|Checked \d+ packages? in .+|Found \d+ incompatibilit(?:y|ies)", line))
checker = root / "pm" / "pip_check.py"
if valid and checker.is_file():
    # Load only this stdlib module; importing the PM facade is unnecessary.
    spec = importlib.util.spec_from_file_location("stock_pip_check", checker)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    valid = module.unexpected_incompatibilities(report, root / "uv.lock") == []
if not valid:
    print(report, file=sys.stderr)
    sys.exit(1)
print("Stock dependency check accepted only pinned override mismatches.", file=sys.stderr)
PY_CHECK
}

stock_import_smoke() (
  local smoke_root="" smoke_parent="${run_root:-${TMPDIR:-/tmp}}" status=0 native=0
  stock_smoke_cleanup() {
    local original_status="$?" cleanup_status=0
    if [[ -n "$smoke_root" ]]; then
      stock_remove_tree "$smoke_root" "$smoke_parent" || cleanup_status=$?
      if [[ "$cleanup_status" != 0 ]]; then
        echo "stock_cleanup_failed: smoke tree" >&2
        if [[ "$original_status" == 0 ]]; then original_status="$cleanup_status"; fi
      fi
    fi
    exit "$original_status"
  }
  trap stock_smoke_cleanup EXIT
  smoke_root="$(mktemp -d "$smoke_parent/import-smoke.XXXXXX")" || status=$?
  if [[ "$status" != 0 || -z "$smoke_root" ]]; then
    echo "stock_smoke_mktemp_failed" >&2
    if [[ "$status" == 0 ]]; then status=1; fi
    return "$status"
  fi
  trap 'exit 130' INT
  trap 'exit 143' TERM
  if [[ "$hermes_commit" == bf0203a794a07aac3ff764972ab9087baa4e4f4e ||
        "${stock_latest_mode:-0}" == 1 || -f "$source_root/gateway/run_runtime.py" ]]; then
    native=1
  fi
  # Imports may initialize stock's home/cache; keep them out of a real profile.
  HOME="$smoke_root" HERMES_HOME="$smoke_root" XDG_CACHE_HOME="$smoke_root/cache" \
    PYTHONDONTWRITEBYTECODE=1 "$1" - "$source_root" "$native" <<'PY_SMOKE' || status=$?
import sys
sys.path.insert(0, sys.argv[1])
import websockets, yaml
assert websockets.__version__ == "15.0.1" and yaml.__version__ == "6.0.3"
from gateway.config import GatewayConfig, PlatformConfig, Platform
from gateway.platform_registry import platform_registry
from gateway.relay import register_relay_adapter
from gateway.run import GatewayRunner
if sys.argv[2] == "1":
    import gateway.session_controls, gateway.run_runtime
    from gateway.run_bootstrap import _start_gateway_start_control_socket
    from gateway.runtime_ownership import process_ownership
    from gateway.run_api import stop_gateway_api
PY_SMOKE
  if [[ "$status" != 0 ]]; then
    echo "Stock verification refused: gateway import smoke failed." >&2
    return "$status"
  fi
)

stock_prepare_cache() {
  # Task/CI-supplied immutable inputs need no cache preparation, lock export,
  # dependency resolution, or writes beside the read-only upstream checkout.
  # The proof still verifies the exact commit and clean source before imports.
  # UPSTREAM alone is the gate's cache export. An explicit PYTHON opts into a
  # supplied runtime and must have a matching source rather than falling back.
  if [[ "${stock_command_mode:-}" == "" && "${HERMES_STOCK_LOCAL_ONLY:-0}" != 1 &&
        -n "${UNBOUND_TEST_HERMES_PYTHON:-}" ]]; then
    if [[ "${UNBOUND_TEST_HERMES_PYTHON:-}" != /* ||
          "${UNBOUND_TEST_HERMES_UPSTREAM:-}" != /* ||
          ! -x "$UNBOUND_TEST_HERMES_PYTHON" || ! -d "$UNBOUND_TEST_HERMES_UPSTREAM" ]]; then
      echo "Stock supplied runtime refused: absolute existing inputs required." >&2
      return 1
    fi
    if ! PYTHONDONTWRITEBYTECODE=1 "$UNBOUND_TEST_HERMES_PYTHON" -c \
      'import websockets, yaml; assert websockets.__version__ == "15.0.1" and yaml.__version__ == "6.0.3"'; then
      echo "Stock supplied runtime refused: installed transport dependencies changed." >&2
      return 1
    fi
    export PYTHONDONTWRITEBYTECODE=1
    source_root="$UNBOUND_TEST_HERMES_UPSTREAM"
    python_command=("$UNBOUND_TEST_HERMES_PYTHON")
    return
  fi
  # A cache miss is an admission outcome, not an integrity failure. The unit
  # may retry preparation under an exclusive lock; dirty inputs still fail.
  local cache_read_only="${UNBOUND_STOCK_CACHE_READ_ONLY:-0}"
  if [[ "$cache_read_only" == 1 && ! -d "$cache_root" ]]; then
    echo "Stock cache needs exclusive preparation." >&2
    return 75
  fi
  if [[ "${HERMES_STOCK_LOCAL_ONLY:-0}" == "1" ]]; then
    if [[ ! -e "$source_root/.git" ]] ||
       [[ "$(GIT_OPTIONAL_LOCKS=0 git -C "$source_root" rev-parse HEAD)" != "$hermes_commit" ]]; then
      echo "Stock local verification refused: pinned source is missing or changed." >&2
      exit 1
    fi
    if ! GIT_OPTIONAL_LOCKS=0 git -C "$source_root" diff --quiet "$hermes_commit" --; then
      echo "Stock local verification refused: pinned source has tracked changes (including uv.lock)." >&2
      exit 1
    fi
    if [[ -z "${HERMES_STOCK_PYTHON:-}" ]] || ! "$HERMES_STOCK_PYTHON" -c 'import websockets, yaml; assert websockets.__version__ == "15.0.1" and yaml.__version__ == "6.0.3"'; then
      echo "Stock local verification refused: installed Python dependencies are missing." >&2
      exit 1
    fi
    mkdir -p "$cache_root"
    stock_latest_requirements >/dev/null
    if ! stock_check_dependencies "$HERMES_STOCK_PYTHON"; then
      echo "Stock local verification refused: installed Python dependencies are inconsistent." >&2
      exit 1
    fi
    stock_import_smoke "$HERMES_STOCK_PYTHON"
    python_command=("$HERMES_STOCK_PYTHON")
    return
  fi
  mkdir -p "$cache_root"
  if [[ ! -d "$source_root/.git" ]]; then
    if [[ "$cache_read_only" == 1 ]]; then
      echo "Stock source needs exclusive preparation." >&2
      return 75
    fi
    if [[ -e "$source_root" ]]; then
      echo "Hermes stock cache exists but is not a Git checkout: $source_root" >&2
      exit 1
    fi
    git init "$source_root"
    git -C "$source_root" remote add origin https://github.com/NousResearch/hermes-agent.git
  fi

  current_commit="$(GIT_OPTIONAL_LOCKS=0 git -C "$source_root" rev-parse HEAD 2>/dev/null || true)"
  if [[ "$current_commit" != "$hermes_commit" ]]; then
    if [[ "$cache_read_only" == 1 ]]; then
      echo "Stock pin needs exclusive preparation." >&2
      return 75
    fi
    git -C "$source_root" fetch --depth 1 origin "$hermes_commit"
    git -C "$source_root" checkout --detach FETCH_HEAD
  fi

  if [[ "$(GIT_OPTIONAL_LOCKS=0 git -C "$source_root" rev-parse HEAD)" != "$hermes_commit" ]] ||
     ! GIT_OPTIONAL_LOCKS=0 git -C "$source_root" diff --quiet "$hermes_commit" --; then
    echo "Stock verification refused: pinned source is missing or changed (including uv.lock)." >&2
    exit 1
  fi

  # Both pins leave a persistent interpreter for connector's offline step.
  # A stamp alone is insufficient: verify installed packages have not drifted.
  local requirements inputs installed
  requirements="$(stock_latest_requirements)"
  inputs="commit=$hermes_commit python=$(python3.14 -c 'import sys; print(sys.version)' | head -1) websockets==15.0.1 PyYAML==6.0.3 requirements=$(sha256sum "$requirements" | cut -d' ' -f1)"
  if [[ ! -x "$venv_root/bin/python" || "$(cat "$venv_root/.inputs" 2>/dev/null || true)" != "$inputs" ]]; then
    if [[ "$cache_read_only" == 1 ]]; then
      echo "Stock interpreter needs exclusive preparation." >&2
      return 75
    fi
    stock_remove_tree "$venv_root" "$cache_root"
    uv venv --python python3.14 "$venv_root"
    uv pip install --no-deps --python "$venv_root/bin/python" -r "$requirements"
    uv pip install --python "$venv_root/bin/python" websockets==15.0.1 PyYAML==6.0.3
    uv pip freeze --python "$venv_root/bin/python" > "$venv_root/.packages"
  fi
  installed="$(uv pip freeze --python "$venv_root/bin/python")"
  if [[ "$installed" != "$(cat "$venv_root/.packages")" ]] ||
     ! stock_check_dependencies "$venv_root/bin/python" ||
     ! "$venv_root/bin/python" -c 'import websockets, yaml; assert websockets.__version__ == "15.0.1" and yaml.__version__ == "6.0.3"'; then
    echo "Stock verification refused: cached Python dependencies changed." >&2
    exit 1
  fi
  stock_import_smoke "$venv_root/bin/python"
  # Commit the stamp only after validation and imports succeed.
  if [[ "$cache_read_only" != 1 ]]; then
    printf '%s' "$inputs" > "$venv_root/.inputs"
  fi
  python_command=("$venv_root/bin/python")
}

stock_use_snapshot() {
  if [[ -z "${HERMES_STOCK_LOCAL_CHECKOUT:-}${UNBOUND_TEST_HERMES_PYTHON:-}" ]]; then
    if [[ "${UNBOUND_STOCK_CACHE_READ_ONLY:-0}" != 1 ]]; then
      local stock_source_status
      stock_source_status="$(GIT_OPTIONAL_LOCKS=0 git -C "$source_root" status --porcelain=v1 --untracked-files=all)" || return 1
      if [[ -n "$stock_source_status" ]]; then
        echo "Stock publication refused: source has local changes." >&2
        return 1
      fi
      snapshot_root="$(python3 "$relay_root/test/stock-snapshot.py" publish "$cache_root" --pin "$hermes_commit")"
      printf '%s\n' "$snapshot_root" >"$cache_root/.snapshot.pending"
      mv "$cache_root/.snapshot.pending" "$cache_root/.snapshot"
    elif [[ ! -f "$cache_root/.snapshot" ]]; then
      echo "Stock snapshot needs exclusive preparation." >&2
      return 75
    fi
    snapshot_root="$(cat "$cache_root/.snapshot")"
    if [[ "$snapshot_root" != "$cache_root/snapshots/$hermes_commit/"* || "$snapshot_root" == *'/../'* ]]; then
      echo "Stock snapshot path refused." >&2
      return 1
    fi
    python3 "$relay_root/test/stock-snapshot.py" verify "$snapshot_root" --pin "$hermes_commit" >/dev/null
    source_root="$snapshot_root/source"
    venv_root="$snapshot_root/venv"
    python_command=("$venv_root/bin/python")
    export PYTHONDONTWRITEBYTECODE=1
    stock_import_smoke "$venv_root/bin/python"
  fi
}

stock_start_relay() {
  WRANGLER_WRITE_LOGS=false "$relay_root/node_modules/.bin/wrangler" dev \
    --config "$relay_root/test/wrangler.stock.jsonc" \
    --local \
    --var "STOCK_INSTANCE_ID:$stock_instance_id" \
    --inspector-port 0 \
    --persist-to "$state_root" \
    --ip 127.0.0.1 \
    --port "$relay_port" \
    >"$relay_log" 2>&1 &
  relay_pid=$!
}

stock_prune_latest_cache() {
  # Keep the pinned cache separate and retain only the selected release here.
  python3 -B - "$1" "$2" "$stock_test_root/stock-snapshot.py" <<'PY_CACHE'
import pathlib, re, runpy, sys
remove_tree = runpy.run_path(sys.argv[3])["remove_tree"]
root = pathlib.Path(sys.argv[1])
for entry in root.iterdir():
    if (entry.name != sys.argv[2] and re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", entry.name)
            and entry.is_dir() and not entry.is_symlink()):
        remove_tree(entry, root)
PY_CACHE
}

# Latest stock release only (connector/test/e2e/stock-approval-latest/README.md).
# The PR gate never runs these; only the latest-release job below does, by these
# exact paths. connector/test/e2e/stock-approval-latest/latest-only.test.ts keeps
# this list and that folder equal, in both directions.
stock_latest_only_cases=(
  connector/test/e2e/stock-approval-latest/delegated-card-gap.latest.ts
  connector/test/e2e/stock-approval-latest/delegated-oldest.latest.ts
  connector/test/e2e/stock-approval-latest/delegated-timeout.latest.ts
  connector/test/e2e/stock-approval-latest/delegated-typed.latest.ts
)

# Completion evidence: every latest-only file passed exactly one case, by title.
# A missing report, a missing file, a skip or zero cases is red.
stock_latest_only_evidence() {
  python3 -B - "$1" "$2" "${@:3}" <<'PY_LATEST_ONLY'
import os, sys, xml.etree.ElementTree as ET
report, connector, files = sys.argv[1], sys.argv[2], sys.argv[3:]
try:
    suites = ET.parse(report).getroot().iter("testsuite")
except (OSError, ET.ParseError) as error:
    sys.exit(f"stock_latest_only_not_run: no completion report ({error})")
by_file = {os.path.normpath(os.path.join(connector, s.get("file") or "")): s for s in suites}
missing = []
for path in files:
    suite = by_file.get(os.path.normpath(path))
    cases = [] if suite is None else list(suite.iter("testcase"))
    if (len(cases) != 1 or suite.get("failures", "0") != "0" or suite.get("skipped", "0") != "0"
            or any(c.find(tag) is not None for c in cases for tag in ("failure", "error", "skipped"))):
        missing.append(path)
        continue
    print(f"Latest-only case ran: {cases[0].get('name')}")
if missing:
    sys.exit("stock_latest_only_not_run: " + ", ".join(missing))
print(f"Latest-only cases ran: {len(files)} of {len(files)}")
PY_LATEST_ONLY
}

# Credential cases the latest-release job also runs, on the newest release.
stock_latest_credential_files=(
  connector/test/e2e-layer/agent-credentials.test.ts
  connector/test/e2e-layer/agent-credentials-b.test.ts
  connector/test/e2e-layer/agent-credentials-c.test.ts
  connector/test/e2e-layer/agent-credentials-d.test.ts
  connector/test/e2e-layer/agent-credentials-e.test.ts
  connector/test/e2e-layer/agent-credentials-f.test.ts
  connector/test/e2e-layer/agent-credentials-g.test.ts
  connector/test/e2e-layer/agent-credentials-h.test.ts
  connector/test/e2e-layer/credential-live-writer.test.ts
  connector/test/e2e-layer/credentials-lifecycle.test.ts
  connector/test/e2e-layer/credentials-launcher.test.ts
  connector/test/e2e-layer/model-verification.test.ts
  connector/test/core/sweep-credentials.test.ts
)

# Every listed file needs a passed case and no failure or error. Bun reports a
# case removed by the name filter as <skipped/>: neither a pass nor a failure.
stock_latest_credential_evidence() {
  python3 -B - "$1" "$2" "${@:3}" <<'PY_CREDENTIALS'
import os, sys, xml.etree.ElementTree as ET
report, connector, files = sys.argv[1], sys.argv[2], sys.argv[3:]
try:
    cases = list(ET.parse(report).getroot().iter("testcase"))
except (OSError, ET.ParseError) as error:
    sys.exit(f"stock_latest_credentials_not_passed: no completion report ({error})")
red = []
for path in map(os.path.normpath, files):
    own = [c for c in cases if os.path.normpath(os.path.join(connector, c.get("file") or "")) == path]
    failed = [c for c in own if c.find("failure") is not None or c.find("error") is not None]
    passed = len(own) - len(failed) - sum(c.find("skipped") is not None for c in own)
    print(f"Credential cases passed: {passed} in {path}")
    if failed or passed < 1:
        red.append(path)
if red:
    sys.exit("stock_latest_credentials_not_passed: " + ", ".join(red))
PY_CREDENTIALS
}

stock_main() (
  set -euo pipefail
  stock_cohort=all
  if [[ "${1:-}" == --cohort=* ]]; then
    stock_cohort="${1#--cohort=}"
    case "$stock_cohort" in rich|linked|public|lifecycle) ;; *) echo "Unknown stock cohort: $stock_cohort" >&2; exit 64 ;; esac
    shift
  fi
  if [[ "$stock_cohort" == lifecycle ]]; then
    if (( $# != 0 )); then echo "Lifecycle selector accepts no preparation/release mode." >&2; exit 64; fi
    relay_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
    python3 -B "$relay_root/test/test_stock_cohorts.py" -v
    python3 -B "$relay_root/test/test_stock_cache_cleanup.py" -v
    exec python3 -B "$relay_root/test/test_stock_fixture_lifecycle.py" -v
  fi
  if [[ "$stock_cohort" != all && $# != 0 ]]; then
    echo "Scenario selectors require prepared pinned inputs and accept no release/preparation mode." >&2
    exit 64
  fi
  if [[ "$stock_cohort" != all ]]; then export UNBOUND_STOCK_CACHE_READ_ONLY=1; fi
  stock_command_mode="${1:-}"
  relay_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  repo_root="$(cd "$relay_root/.." && pwd)"
  hermes_commit="d923a5eb487a17c0a68801bba9ef0f56c81040a8"  # v0.22.2
  cache_root="${HERMES_STOCK_CACHE_ROOT:-$repo_root/build/hermes-stock-v0.22.2}"
  if (( $# > 1 )) || [[ "${1:-}" != "" && "${1:-}" != "--latest-release" && "${1:-}" != "--prepare-native" && "${1:-}" != "--prepare-pinned" ]]; then
    echo "Usage: bash test/run-stock-hermes.sh [--cohort=rich|linked|public|lifecycle] [--latest-release|--prepare-native|--prepare-pinned]" >&2
    exit 1
  fi
  if [[ "${1:-}" == --latest-release && "${UNBOUND_STOCK_CACHE_READ_ONLY:-0}" == 1 ]]; then
    echo "Latest stock pruning requires an exclusive cache lock." >&2
    exit 64
  fi
  if [[ "${UNBOUND_STOCK_CACHE_READ_ONLY:-0}" == 1 ]]; then
    export PYTHONDONTWRITEBYTECODE=1
  fi
  if [[ -n "${HERMES_STOCK_LOCAL_CHECKOUT:-}" ]] &&
     [[ "${HERMES_STOCK_LOCAL_ONLY:-0}" != "1" || "${1:-}" == "--latest-release" || "$HERMES_STOCK_LOCAL_CHECKOUT" != /* ]]; then
    echo "Stock checkout mode needs an absolute local checkout and HERMES_STOCK_LOCAL_ONLY=1." >&2
    exit 1
  fi
  # Direct cache users enter the shared host protocol through the wrapper;
  # planned commands already own admission and this cache lock.
  stock_lock=hermes-pinned
  stock_selected_cache="$cache_root"
  if [[ "${1:-}" == --prepare-native ]]; then
    stock_lock=hermes-native
    stock_selected_cache="${HERMES_STOCK_NATIVE_CACHE_ROOT:-$repo_root/build/hermes-stock-v0.22.5}"
  elif [[ "${1:-}" == --latest-release ]]; then
    stock_lock=hermes-latest
    stock_selected_cache="${HERMES_STOCK_LATEST_CACHE_ROOT:-$repo_root/build/hermes-stock-latest}"
  fi
  if [[ -n "${RUNNER_TOOL_CACHE:-}" && "$stock_selected_cache" == "$RUNNER_TOOL_CACHE/unboundchat/"* &&
        "${UNBOUND_STOCK_CACHE_LOCKED:-}" != "$stock_lock" ]]; then
    stock_mode=exclusive
    if [[ "${UNBOUND_STOCK_CACHE_READ_ONLY:-0}" == 1 ]]; then stock_mode=shared; fi
    export UNBOUND_STOCK_CACHE_LOCKED="$stock_lock"
    exec bash "$repo_root/tool/ci/with_resources.sh" \
      --lock="$stock_lock:$stock_mode" -- bash "$0" "$@"
  fi
  if [[ "${1:-}" == "--latest-release" ]]; then
    if [[ "${HERMES_STOCK_LOCAL_ONLY:-0}" == "1" ]]; then
      echo "Stock latest verification needs network access; local-only mode refuses it." >&2
      exit 1
    fi
    release="$(git ls-remote --tags https://github.com/NousResearch/hermes-agent.git | python3 "$relay_root/test/stock-release-tag.py")"
    read -r hermes_tag hermes_commit <<<"$release"
    latest_cache_root="${HERMES_STOCK_LATEST_CACHE_ROOT:-$repo_root/build/hermes-stock-latest}"
    mkdir -p "$latest_cache_root"
    stock_prune_latest_cache "$latest_cache_root" "$hermes_tag"
    cache_root="$latest_cache_root/$hermes_tag"
    stock_latest_mode=1
    echo "Newest stock Hermes release: $hermes_tag ($hermes_commit)"
  fi
  if [[ "${1:-}" == "--prepare-native" ]]; then
    hermes_commit="bf0203a794a07aac3ff764972ab9087baa4e4f4e"  # v0.22.5
    cache_root="${HERMES_STOCK_NATIVE_CACHE_ROOT:-$repo_root/build/hermes-stock-v0.22.5}"
  fi
  source_root="$cache_root/source"
  if [[ -n "${HERMES_STOCK_LOCAL_CHECKOUT:-}" ]]; then
    if [[ "${HERMES_STOCK_LOCAL_ONLY:-0}" != "1" || "${stock_latest_mode:-0}" == "1" || "$HERMES_STOCK_LOCAL_CHECKOUT" != /* ]]; then
      echo "Stock checkout mode needs an absolute local checkout and HERMES_STOCK_LOCAL_ONLY=1." >&2
      exit 1
    fi
    source_root="$HERMES_STOCK_LOCAL_CHECKOUT"
  fi
  if [[ "${HERMES_STOCK_LOCAL_ONLY:-0}" == "1" ]]; then
    if [[ "${1:-}" != "--prepare-native" ]]; then
      hermes_commit="${HERMES_STOCK_EXPECTED_COMMIT-$hermes_commit}"
    fi
    if [[ ! "$hermes_commit" =~ ^[0-9a-f]{40}$ ]]; then
      echo "Stock local verification needs a full HERMES_STOCK_EXPECTED_COMMIT pin." >&2
      exit 1
    fi
  fi
  export HERMES_STOCK_EXPECTED_COMMIT="$hermes_commit"
  venv_root="$cache_root/venv"
  # Resolve the supplied ../build path before the private-root identity checks.
  stock_tmp_root="$(cd "${TMPDIR:-/tmp}" && pwd -P)"
  run_root=""
  relay_pid=""
  trap 'status=$?; cleanup_status=0; stock_cleanup "$status" || cleanup_status=$?; exit "$cleanup_status"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  stock_init_run
  if [[ "${UNBOUND_STOCK_CACHE_READ_ONLY:-0}" == 1 &&
        -z "${HERMES_STOCK_LOCAL_CHECKOUT:-}${UNBOUND_TEST_HERMES_PYTHON:-}" ]]; then
    # Readers use only the committed immutable publication, never mutable staging.
    stock_use_snapshot
  else
    if [[ -z "${HERMES_STOCK_LOCAL_CHECKOUT:-}${UNBOUND_TEST_HERMES_PYTHON:-}" ]]; then
      mkdir -p "$cache_root"
      exec {stock_prepare_fd}>"$cache_root/.prepare.lock"
      flock -x "$stock_prepare_fd"
    fi
    stock_prepare_cache
    stock_use_snapshot
    if [[ -n "${stock_prepare_fd:-}" ]]; then
      flock -u "$stock_prepare_fd"
      exec {stock_prepare_fd}>&-
    fi
  fi
  if [[ "${1:-}" == "--prepare-pinned" ]]; then
    echo "Stock pinned Hermes prepared."
    exit 0
  fi
  if [[ "${1:-}" == "--prepare-native" ]]; then
    echo "Stock native Hermes prepared: v0.22.5 ($hermes_commit)"
    return
  fi
  stock_choose_port
  stock_start_relay
  stock_wait_ready
  if [[ -f "$run_root/endpoint" ]]; then base_url="$(cat "$run_root/endpoint")"; fi
  echo "Stock relay listener: $base_url"
  if [[ "$stock_cohort" == all || "$stock_cohort" == lifecycle ]]; then
    TMPDIR="$run_root" "${python_command[@]}" "$relay_root/test/test_stock_cohorts.py" -v
    TMPDIR="$run_root" "${python_command[@]}" "$relay_root/test/test_stock_cache_cleanup.py" -v
    TMPDIR="$run_root" "${python_command[@]}" "$relay_root/test/test_stock_fixture_lifecycle.py" -v
    if [[ "$stock_cohort" == lifecycle ]]; then return; fi
  fi
  HERMES_STOCK_RELAY_PID="$relay_pid" TMPDIR="$run_root" "${python_command[@]}" "$relay_root/test/stock-hermes-v2026.8.31.py" \
    --hermes-source "$source_root" \
    --base-url "$base_url" --cohort "$stock_cohort"
  if [[ "${stock_latest_mode:-0}" == "1" ]]; then
    cd "$repo_root/connector"
    HERMES_STOCK_CACHE_ROOT="$cache_root" \
    HERMES_STOCK_NATIVE_CACHE_ROOT="$cache_root" \
    UNBOUND_TEST_HERMES_PYTHON="${python_command[0]}" \
    UNBOUND_TEST_HERMES_UPSTREAM="$source_root" \
    UNBOUND_TEST_HERMES_NATIVE_PYTHON="${python_command[0]}" \
    UNBOUND_TEST_HERMES_NATIVE_UPSTREAM="$source_root" \
      bash "$repo_root/connector/test/helpers/run-stock-tests.sh" --concurrency=2 \
        --reporter=junit --reporter-outfile="$run_root/latest-connector.xml" \
        "$repo_root"/connector/test/e2e/stock-approval-*.test.ts \
        "${stock_latest_only_cases[@]/#/$repo_root/}"
    stock_latest_only_evidence "$run_root/latest-connector.xml" "$repo_root/connector" \
      "${stock_latest_only_cases[@]/#/$repo_root/}"
    # Titles name the pinned slots; both slots hold the newest release here, so
    # the filter drops the v0.22.2 twins and each case runs once.
    echo "Credential cases, second slot: $hermes_tag ($hermes_commit)"
    HERMES_STOCK_CACHE_ROOT="$cache_root" \
    HERMES_STOCK_NATIVE_CACHE_ROOT="$cache_root" \
    UNBOUND_TEST_HERMES_PYTHON="${python_command[0]}" \
    UNBOUND_TEST_HERMES_UPSTREAM="$source_root" \
    UNBOUND_TEST_HERMES_NATIVE_PYTHON="${python_command[0]}" \
    UNBOUND_TEST_HERMES_NATIVE_UPSTREAM="$source_root" \
      bash "$repo_root/connector/test/helpers/run-stock-tests.sh" --concurrency=2 \
        --reporter=junit --reporter-outfile="$run_root/latest-credentials.xml" \
        --test-name-pattern='v0\.22\.5|real stock|stock venv|stock configuration' \
        "${stock_latest_credential_files[@]/#/$repo_root/}"
    stock_latest_credential_evidence "$run_root/latest-credentials.xml" "$repo_root/connector" \
      "${stock_latest_credential_files[@]/#/$repo_root/}"
  fi
)

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  stock_main "$@"
fi
