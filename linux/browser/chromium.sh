#!/bin/sh
# Mount capability belongs to trusted helper setup. Chromium has no capability
# to remount or enlarge scratch; it still creates its normal namespace sandbox.
exec /usr/bin/setpriv --inh-caps=-all --ambient-caps=-all --bounding-set=-all -- "${UNBOUND_BROWSER_EXECUTABLE:?}" "$@"
