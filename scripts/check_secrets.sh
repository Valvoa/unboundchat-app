#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

usage() {
  cat <<'EOF'
Usage: scripts/check_secrets.sh --range <git-range>
       scripts/check_secrets.sh --full-history
       scripts/check_secrets.sh --staged
       scripts/check_secrets.sh --worktree

--full-history scans HEAD history and tags. Use --range for unmerged branches.

--worktree scans everything a commit could pick up: staged and unstaged changes
to tracked files plus untracked files that are not ignored.

Set GITLEAKS_BIN to an explicit Gitleaks executable when it is not on PATH.
EOF
}

scope=""
log_opts=""
case "${1:-}" in
  --range)
    if [[ $# -ne 2 || -z "${2:-}" ]]; then
      usage >&2
      exit 2
    fi
    scope="$2"
    log_opts="$2"
    ;;
  --full-history)
    if [[ $# -ne 1 ]]; then
      usage >&2
      exit 2
    fi
    scope="--full-history"
    # Scan HEAD history and tags here. Per-PR --range scans cover unmerged branches.
    history_refs=(HEAD --tags)
    log_opts="${history_refs[*]}"
    ;;
  --staged)
    if [[ $# -ne 1 ]]; then
      usage >&2
      exit 2
    fi
    scope="--staged"
    ;;
  --worktree)
    if [[ $# -ne 1 ]]; then
      usage >&2
      exit 2
    fi
    scope="--worktree"
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac

is_forbidden_path() {
  local path="${1,,}"

  case "$path" in
    node_modules/*|*/node_modules/*|*.pfx|*.p12|*.jks|*.keystore|*.p8|key.properties|*/key.properties|r2_cloudflare_token.txt|*/r2_cloudflare_token.txt|oauth/client_secret_*.json|*/oauth/client_secret_*.json|.r2config|*/.r2config|.sentryconfig|*/.sentryconfig|.appstoreconnect|*/.appstoreconnect|.agent-test-env|*/.agent-test-env|.openrouter_key|*/.openrouter_key|.update-manifest-signing|*/.update-manifest-signing)
      return 0
      ;;
  esac

  local name="${path##*/}"
  case "$name" in
    .env.example|.env.*.example)
      return 1
      ;;
    .env|.env.*)
      return 0
      ;;
  esac

  return 1
}

# Uncommitted work is invisible to a commit range, so --worktree stages it into
# a throwaway index and reuses the --staged diff. The real index, the working
# tree and the branch are never touched; .gitignore still decides what counts.
pending_index_dir=""
scanner_stderr=""
cleanup() {
  if [[ -n "$scanner_stderr" ]]; then
    rm -- "$scanner_stderr"
  fi
  if [[ -n "$pending_index_dir" ]]; then
    rm -rf "$pending_index_dir"
  fi
}
trap cleanup EXIT
if [[ "$scope" == "--worktree" ]]; then
  pending_index_dir="$(mktemp -d "$(git rev-parse --absolute-git-dir)/check-secrets.XXXXXX")"
  export GIT_INDEX_FILE="$pending_index_dir/index"
  if git rev-parse --verify --quiet HEAD >/dev/null; then
    git read-tree HEAD
  else
    git read-tree --empty
  fi
  git add --all
fi

forbidden_paths=()
if [[ "$scope" == "--full-history" ]]; then
  if ! objects="$(git rev-list --objects "${history_refs[@]}")"; then
    printf 'Secret scan could not list Git objects in full history.\n' >&2
    exit 1
  fi
  while IFS=' ' read -r _object path; do
    [[ -n "${path:-}" ]] || continue
    if is_forbidden_path "$path"; then
      forbidden_paths+=("$path")
    fi
  done <<< "$objects"
else
  diff_scope=("$scope")
  if [[ "$scope" == "--staged" || "$scope" == "--worktree" ]]; then
    diff_scope=(--cached)
  fi
  if ! changed_paths="$(git diff --name-only --diff-filter=ACMRT "${diff_scope[@]}")"; then
    printf 'Secret scan could not list changed paths for %s.\n' "$scope" >&2
    exit 1
  fi
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    if is_forbidden_path "$path"; then
      forbidden_paths+=("$path")
    fi
  done <<< "$changed_paths"
fi

if [[ ${#forbidden_paths[@]} -gt 0 ]]; then
  printf 'Secret scan rejected forbidden credential paths:\n' >&2
  printf '  %s\n' "${forbidden_paths[@]}" | sort -u >&2
  exit 1
fi

# Credential files used by local release tooling must never be readable by
# another local account. Missing files are expected on clean workstations.
if command -v stat >/dev/null 2>&1; then
  shopt -s nullglob
  local_secret_paths=(
    R2_cloudflare_token.txt
    android/key.properties
    admin/.env.local
    website/.env.local
    oauth/client_secret_*.json
    scripts/.r2config
    scripts/.sentryconfig
    scripts/.agent-test-env
    scripts/.openrouter_key
    scripts/.appstoreconnect
    scripts/.update-manifest-signing
  )
  if [[ "${OSTYPE:-}" == msys* || "${OSTYPE:-}" == cygwin* ]]; then
    manifest_key_home="${USERPROFILE:-}"
  else
    manifest_key_home="${HOME:-}"
  fi
  if [[ -n "$manifest_key_home" ]]; then
    local_secret_paths+=(
      "$manifest_key_home/.config/unboundchat/update-manifest-signing"
    )
  fi
  for path in "${local_secret_paths[@]}"; do
    [[ -f "$path" ]] || continue
    if mode="$(stat -c '%a' "$path" 2>/dev/null)"; then
      :
    elif mode="$(stat -f '%Lp' "$path" 2>/dev/null)"; then
      :
    else
      printf 'Secret scan could not inspect permissions for %s\n' "$path" >&2
      exit 1
    fi
    if (( (8#$mode & 077) != 0 )); then
      printf 'Secret file must be mode 600: %s (mode %s)\n' "$path" "$mode" >&2
      exit 1
    fi
  done
fi

if [[ -n "${GITLEAKS_BIN:-}" ]]; then
  gitleaks_bin="$GITLEAKS_BIN"
elif command -v gitleaks >/dev/null 2>&1; then
  gitleaks_bin="$(command -v gitleaks)"
else
  printf 'Gitleaks is required. Install v8.30.1 or set GITLEAKS_BIN.\n' >&2
  exit 1
fi

scanner_stderr="$(mktemp "${TMPDIR:-/tmp}/check-secrets-stderr.XXXXXX")"
scanner_status=0
if [[ "$scope" == "--staged" || "$scope" == "--worktree" ]]; then
  "$gitleaks_bin" git \
    --config .gitleaks.toml \
    --no-banner \
    --no-color \
    --redact \
    --staged \
    --verbose \
    . 2>"$scanner_stderr" || scanner_status=$?
else
  "$gitleaks_bin" git \
    --config .gitleaks.toml \
    --log-opts="$log_opts" \
    --no-banner \
    --redact \
    . 2>"$scanner_stderr" || scanner_status=$?
fi
cat "$scanner_stderr" >&2
if (( scanner_status != 0 )); then
  exit "$scanner_status"
fi
# Gitleaks 8.30.1 can report Git subprocess errors and still exit successfully.
if grep -Eq '(^|[[:space:]])ERR[[:space:]]+\[git\]([[:space:]]|$)' "$scanner_stderr"; then
  printf 'Secret scan could not read Git input.\n' >&2
  exit 1
else
  grep_status=$?
  if (( grep_status != 1 )); then
    printf 'Secret scan could not check Gitleaks diagnostics.\n' >&2
    exit "$grep_status"
  fi
fi

# Say what was actually covered: a green line over an empty range must not read
# as if pending work had been scanned.
case "$scope" in
  --staged | --worktree)
    if ! path_count="$(git diff --cached --name-only | wc -l | tr -d ' ')"; then
      printf 'Secret scan could not count changed paths for %s.\n' "$scope" >&2
      exit 1
    fi
    printf 'Secret scan passed (%s, %s changed paths).\n' "$scope" "$path_count"
    ;;
  --full-history)
    printf 'Secret scan passed (%s).\n' "$log_opts"
    ;;
  *)
    commits="$(git rev-list --count "$scope")"
    pending="$(git status --porcelain --untracked-files=normal | wc -l | tr -d ' ')"
    if [[ "$pending" -gt 0 ]]; then
      printf 'Secret scan passed (%s, %s commits); %s uncommitted paths were NOT scanned, run --worktree for them.\n' \
        "$scope" "$commits" "$pending"
    else
      printf 'Secret scan passed (%s, %s commits).\n' "$scope" "$commits"
    fi
    ;;
esac
