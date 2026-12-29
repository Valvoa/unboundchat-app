# Offline QuickJS WASM rebuild

The public source snapshot omits `assets/agent_code/quickjs/owned_runtime.wasm`
because the build pinned before 2026-11-13 embedded a personal build path; the
export lane (2026-10-31) had no pinned compiler to replace it. `build.py` now
remaps the source, toolchain and output roots (step 2). The 2026-11-13 rebuild
from the pinned toolchain produced identical bytes at two source/output
locations and contains no host path; it is the installed package. Restoring it
to the public snapshot remains the snapshot owner's step 6.

The build inputs and verification entrypoints live in this directory. Do not
replace the package with an unverified compiler output or bypass its integrity
checks. This recipe requires a prepared offline toolchain and a separately
owned build workspace; it performs no downloads or global SDK activation.

1. Prepare the exact Emscripten 4.0.15 archive/installation and Node binary
   identified by `toolchain_manifest.json`. `build.py` verifies archive bytes,
   every installed file, the Asyncify runtime and the Node digest.
2. In a reviewed source change, add Clang flags to `build.py` for
   `-ffile-prefix-map=<source-root>=/src/unboundchat` and
   `-ffile-prefix-map=<toolchain-root>=/toolchain`; remap the detached output
   prefix too if it enters generated inputs. Add `-fdebug-prefix-map` equivalents
   for debug metadata. File-prefix remapping covers `__FILE__` assertion strings.
   Update the `ownedBuildInputs["build.py"]` digest in `source_manifest.json` to
   the reviewed build script. Keep every unchanged source/guest digest intact.
3. Run the build in its required finite cgroup scope: memory 6 GiB, swap 0,
   pids 512, host reserve 20 GiB, deadline 600 seconds and compiler concurrency 2.
   The script requires a fresh output outside the source checkout's parent.
   On a systemd host, `systemd-run --user --scope -p MemoryMax=6G
   -p MemorySwapMax=0 -p TasksMax=512 -p RuntimeMaxSec=600 <command>` gives the
   scope it checks. Supply explicit prepared paths:

   ```sh
   python3 -B tool/agent_code/quickjs_wasm/build.py --build \
     --toolchain-root <installation> --toolchain-archive <pinned-archive> \
     --node <pinned-node> --output <fresh-detached-output>
   ```

4. Inspect the generated WASM import/memory/export contract and build receipt.
   Check both generated artifacts for personal paths, including binary strings
   and debug data. Repeat at a second source/output location and compare the
   WASM/JS hashes to establish reproducibility. Qualify the actual artifact with
   the existing build contracts and runtime suites:

   ```sh
   python3 -B -m unittest discover -s tool/agent_code/quickjs_wasm -p test_build_contract.py
   UNBOUND_QUICKJS_ARTIFACT_DIR=<fresh-detached-output> node --test --test-concurrency=2 \
     tool/agent_code/quickjs_wasm/test_owned_runtime.mjs \
     tool/agent_code/quickjs_wasm/test_guest_parity.mjs \
     tool/agent_code/quickjs_wasm/test_owned_worker_adapter.mjs
   ```

5. Review the new WASM/JS hashes, then update `ARTIFACTS` and
   `SOURCE_MANIFEST_SHA256` in `package_profile.py` to the qualified artifacts and
   reviewed source manifest. The guest-profile digest stays unchanged unless
   the guest registry changed. Generate a fresh detached candidate:

   ```sh
   python3 -B tool/agent_code/quickjs_wasm/package_profile.py \
     --artifact <fresh-detached-output> --output <fresh-candidate> \
     --bootstrap assets/agent_code/quickjs/worker_bootstrap.mjs
   ```

   This verifies all inputs and generates `profile.json` with exact byte counts
   and hashes. Do not hand-edit that generated proof to accept unknown bytes.
6. Install the reviewed candidate. Restore and run the bundled-artifact
   test withheld with the old binary:
   `tool/agent_code/quickjs_wasm/test_package_profile.py`, plus the runtime suites.
   The snapshot owner must remove the two temporary WASM policy denials,
   restore this test to the public snapshot and rerun export/secret scanning.
   Browser/native retirement qualification remains a separate requirement;
   Node fixture success does not establish browser-thread retirement.
