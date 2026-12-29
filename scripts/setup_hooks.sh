#!/bin/sh
# SPDX-License-Identifier: MIT
#
# Configure the repository-managed git hooks.
# Run once after cloning: bash scripts/setup_hooks.sh
#

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

if ! command -v dart >/dev/null 2>&1; then
    echo "Error: Dart is required to configure hooks; install Flutter and retry." >&2
    exit 1
fi

cd "$REPO_ROOT" || exit 1
exec dart run tool/install_hooks.dart "$@"
