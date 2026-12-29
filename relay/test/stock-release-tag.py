# SPDX-License-Identifier: MIT
"""Pick a release from ls-remote output; never performs network I/O."""
import re
import sys

# Match upstream hermes_cli.update_channel.STABLE_TAG_RE. Hermes caps the
# semantic major at three digits to exclude its historical CalVer tags;
# comparing those tags numerically would put old 0.21.x releases above 0.22.x.
STABLE_TAG = r"v(0|[1-9]\d{0,2})\.(0|[1-9]\d*)\.(0|[1-9]\d*)"

def newest_release(text: str) -> tuple[str, str]:
    candidates = {}
    peeled = {}
    for line in text.splitlines():
        match = re.fullmatch(rf"([0-9a-f]{{40}})\s+refs/tags/({STABLE_TAG})(\^\{{\}})?", line)
        if match is None:
            continue
        commit, tag, major, minor, patch, peel = match.groups()
        refs = peeled if peel else candidates
        if tag in refs and refs[tag] != commit:
            raise ValueError("cannot determine newest stock Hermes release: conflicting tag refs")
        refs[tag] = commit
    if not candidates:
        raise ValueError("cannot determine newest stock Hermes release: no upstream stable release tags")
    if peeled.keys() - candidates.keys():
        raise ValueError("cannot determine newest stock Hermes release: peeled tag has no base ref")
    tag = max(candidates, key=lambda value: tuple(int(part) for part in value[1:].split(".")))
    return tag, peeled.get(tag, candidates[tag])

if __name__ == "__main__":
    try:
        print(*newest_release(sys.stdin.read()))
    except ValueError as error:
        sys.exit(str(error))
