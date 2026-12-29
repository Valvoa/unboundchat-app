#!/bin/sh
# The packaged exact-path AppArmor allowance permits this namespace creation.
# exec keeps the parent's pinned helper PID. Chromium keeps its own sandbox.
exec /usr/bin/unshare --user --map-current-user --keep-caps --mount --propagation private -- "$@"
