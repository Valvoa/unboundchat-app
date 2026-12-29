# Reviewed Linux agent browser runtime

Linux releases require the public runtime selected by `browser_runtime.json`.
The stock Chrome-for-Testing payload is not an acceptable replacement: the
reviewed source patch prevents Chromium from restarting an interrupted original
HTTP download as another request. Browser GUID attribution, original response
completion, bounded scratch storage, and joined owner retirement remain required.

Prepare with an exported payload supplied by the build operator:

```sh
python3 tool/linux/prepare_browser.py \
  --chromium-runtime /path/to/reviewed-export \
  --output /path/to/new-browser-stage
```

`UNBOUND_CHROMIUM_RUNTIME` supplies the same explicit input to
`dart run tool/build_linux.dart`. Alternatively place the exact export in the
build cache's `qualified-chromium/<runtime-lock-sha256>` directory. No source
file contains an operator's local export path. Preparation verifies the full
export, including `PROVENANCE.json`, before network activity. It copies the
payload, complete notices, pinned launch helpers, and the lock; CMake and Debian
packaging independently verify the prepared bundle. Missing or mismatched
bytes, incomplete notices, a stock executable, and an unreviewed source version
refuse packaging. The lock is a public source artifact; binaries are not stored
in Git.

The source is Chromium commit `971a7443b0c9b0a9b2860529b33331b76077ec62`.
Apply `chromium-original-response.patch` to the original download implementation
and verify its SHA256 against `patchedSourceSha256`. Use the exact `gnArgs` in
the lock for the `headless:headless_shell` target. Source/runtime preparation
must retain upstream licenses, source and build provenance, and every exported
payload checksum. The recorded export is qualified development evidence;
rebuilding may produce different binary bytes and requires a newly reviewed
lock rather than a checksum exception. Toolchain and dependency pins from the
recorded build must accompany such a rebuild; the source patch alone does not
promise a bit-for-bit reproducible compilation.

For a Chromium security update, update upstream source, reapply/review the small
patch, build in an isolated bounded job, regenerate complete required notices,
and qualify the new payload and installed driver before changing the lock.
Maintain the original POST/redirect/Blob positives, interrupted POST with zero
second request, malformed/oversized original-response refusal, and joined
cancel/deadline/resource retirement. A release build must not silently revert
to stock Chromium while this work is pending.

Linux runtime prerequisites include delegated cgroup-v2 memory/pids controls,
user and mount namespaces, util-linux `unshare`, and `mount`. The package's
exact root-owned launcher/AppArmor allowance preserves Chromium's own sandbox.
Unavailability fails closed; no process-wide SQLite file-size limit or disabled
Chromium sandbox is used.

Installed-helper qualification must set `UNBOUND_TEST_DRIVER`,
`UNBOUND_TEST_LAUNCHER`, and `UNBOUND_TEST_CHROMIUM` to the installed prepared
bundle, and run with its installed Node binary. Tests may not qualify a source
launcher while claiming the installed helper was exercised.

The generated notice artifact covers the actual `//headless:headless_shell` GN
dependency selection. Its provenance explicitly records six source-backed
metadata supplements and two Chromium external-source aliases; the original
upstream parser reports no missing shipped license or parse errors. Original
non-shipped declarations remain classified by the upstream metadata.

Notice review is complete for this pinned target. Independent replay of the
unchanged upstream dependency filter, metadata parser and text generator
verified all 308 selected directories, 302 shipped metadata entries and 135
Rust entries against the retained source inputs.

The prepared combined installed bundle has also passed all 18 native driver controls
with its own Node, launcher, driver and patched Chromium: 13 original response
and browser lifetime controls, held-dialog close fencing, and real private-tmpfs
ENOSPC and active-download Stop, plus authorized and denied popup activation.
All ran without skips under a 3 GiB parent
resource cap with swap disabled; original native processes, cgroups and stages
retired. Preparation and packaging contracts passed 34 tests. These checks
qualify the installed helper bundle; Flutter application packaging and the
required PR gate remain separate acceptance boundaries.
