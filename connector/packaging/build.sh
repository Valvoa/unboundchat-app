#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."

usage() { echo 'Usage: bash packaging/build.sh [--target linux-x64|linux-arm64|darwin-x64|darwin-arm64|all]'; }
target=all
while (($#)); do
  case "$1" in
    --target) [[ $# -ge 2 ]] || { usage >&2; exit 2; }; target=$2; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done
case "$target" in
  all) targets=(linux-x64 linux-arm64)
    if grep -q 'bun-darwin' node_modules/bun-types/bun.d.ts; then targets+=(darwin-x64 darwin-arm64); fi ;;
  linux-x64|linux-arm64|darwin-x64|darwin-arm64) targets=("$target") ;;
  *) usage >&2; exit 2 ;;
esac
mkdir -p packaging/dist
for platform in "${targets[@]}"; do
  # Cross-built x64 uses Bun's baseline CPU target.
  bun_target="bun-$platform"
  if [[ $platform == *-x64 ]]; then bun_target+="-baseline"; fi
  compile_options=(--target "$bun_target")
  host_os=$(uname -s)
  host_arch=$(uname -m)
  case "$host_os/$host_arch" in
    Linux/x86_64) native=linux-x64 ;;
    Linux/aarch64) native=linux-arm64 ;;
    Darwin/x86_64) native=darwin-x64 ;;
    Darwin/arm64) native=darwin-arm64 ;;
    *) native=unknown ;;
  esac
  # Use the installed runtime for native builds: no runtime download needed.
  if [[ $platform == "$native" ]]; then compile_options=(); fi
  bun build --compile --minify --no-compile-autoload-dotenv --no-compile-autoload-bunfig \
    "${compile_options[@]}" src/cli/main.ts --outfile "packaging/dist/unbound-connector-$platform"
done
(
  cd packaging/dist
  artifacts=()
  for platform in "${targets[@]}"; do artifacts+=("unbound-connector-$platform"); done
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${artifacts[@]}" > SHA256SUMS
  else
    shasum -a 256 "${artifacts[@]}" > SHA256SUMS
  fi
)
printf 'Build complete: packaging/dist (%s); SHA256SUMS written.\n' "${targets[*]}"
