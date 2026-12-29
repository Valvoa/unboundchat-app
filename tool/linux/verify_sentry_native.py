# SPDX-License-Identifier: MIT
"""Check out the pinned Sentry Native sources and print verified provenance."""

import json
from pathlib import Path
import re
import shutil
import subprocess
import sys


def load_pin(path):
    try:
        pin = json.loads(path.read_text(encoding="utf-8"))
    except ValueError:
        sys.exit("Invalid Sentry Native pin.")
    if not isinstance(pin, dict):
        sys.exit("Invalid Sentry Native pin.")

    repository, tag, commit, submodules = (
        pin.get(key) for key in ("repository", "tag", "commit", "submodules")
    )
    if (
        not isinstance(repository, str)
        or not re.fullmatch(r"https://github[.]com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository)
        or not isinstance(tag, str)
        or not re.fullmatch(r"[A-Za-z0-9_.-]+", tag)
        or not isinstance(submodules, dict)
        or len(submodules) != 8
        or not all(
            isinstance(value, str) and re.fullmatch(r"[a-f0-9]{40}", value)
            for value in [commit, *submodules.values()]
        )
    ):
        sys.exit("Invalid Sentry Native pin.")
    return repository, tag, commit, submodules


def verify(pin_path, source):
    repository, tag, commit, expected = load_pin(pin_path)
    # Each attempt owns this checkout. Discard partial state from failed fetches.
    if source.exists():
        shutil.rmtree(source)
    source.mkdir(parents=True)
    git = ["git", "-C", str(source)]
    subprocess.run([*git, "init", "--quiet"], check=True)
    subprocess.run([*git, "remote", "add", "origin", repository], check=True)
    subprocess.run([*git, "fetch", "--quiet", "--no-tags", "--depth=1", "origin", commit], check=True)
    subprocess.run([*git, "checkout", "--quiet", "--detach", "FETCH_HEAD"], check=True)
    if subprocess.check_output([*git, "rev-parse", "HEAD"], text=True).strip() != commit:
        sys.exit("Sentry Native pin mismatch (main repository).")

    subprocess.run(
        [*git, "submodule", "update", "--quiet", "--init", "--recursive", "--checkout"],
        check=True,
    )
    status = subprocess.check_output([*git, "submodule", "status", "--recursive"], text=True)
    actual = {}
    for line in status.splitlines():
        if not line.startswith(" "):
            sys.exit("Sentry Native pin mismatch (submodule checkout).")
        revision, path, *_ = line.split()
        actual[path] = revision
    if actual != expected:
        sys.exit("Sentry Native pin mismatch (submodule commits).")

    print(f"sentry-native tag {tag} commit {commit}")
    for path, revision in sorted(actual.items()):
        print(f"submodule {path} commit {revision}")


if __name__ == "__main__":
    verify(Path(__file__).with_name("sentry_native_pin.json"), Path(sys.argv[1]))
