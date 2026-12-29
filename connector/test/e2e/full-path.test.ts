// SPDX-License-Identifier: MIT
/**
 * Opt-in, offline stock-Hermes proof (skipped unless both variables are set):
 * UNBOUND_E2E_HERMES_PYTHON: existing v0.22.2 virtualenv's bin/python.
 * UNBOUND_E2E_HERMES_SRC: stock checkout at
 * 91483c6294d6e4cfc28ea18bf97badff33eb82e0 (read-only, including bytecode).
 *
 * From connector/:
 * UNBOUND_E2E_HERMES_PYTHON="$HOME/hermes-venv/bin/python" \
 * UNBOUND_E2E_HERMES_SRC="$HOME/src/hermes-agent" \
 * bun test test/e2e/full-path.test.ts
 * Requires installed Bun/OpenSSL; all traffic is loopback and scratch is build/e2e.
 *
 * Gate integration: after preparing/verifying the pinned stock fixture, map
 * UNBOUND_TEST_HERMES_PYTHON and UNBOUND_TEST_HERMES_UPSTREAM to these two
 * variables in the connector test process. Require both inputs so a missing
 * fixture fails setup instead of silently skipping this proof. No gate changes
 * are made here; run-stock-tests.sh currently exports only the TEST names.
 */
import "./full-path.e2e";
