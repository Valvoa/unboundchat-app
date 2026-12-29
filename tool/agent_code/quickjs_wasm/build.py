#!/usr/bin/env python3
"""Offline build-only contract. Compilation requires an externally granted scope.

This script never downloads/extracts/installs a compiler, updates a resolver,
changes SDK activation, or writes app assets. Its output is a detached directory.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import subprocess
import tarfile
import time

ROOT = Path(__file__).resolve().parent
SIX_GIB = 6 * 1024**3
RESERVE = 20 * 1024**3
MAX_WASM = 256 * 1024**2
MAX_ARTIFACT = 16 * 1024**2
EXPORTS = ["malloc", "free", "ubq_create", "ubq_eval", "ubq_pump", "ubq_has_job",
           "ubq_deliver_rpc", "ubq_settle", "ubq_reply", "ubq_reply_length", "ubq_destroy",
           "ubq_checkpoint_counter", "ubq_install_module", "ubq_bootstrap", "ubq_profile",
           "ubq_timer_counter", "ubq_run_request", "ubq_timer_delay", "ubq_tick_timers"]
GUEST_NAMES = ["guest_streams.js", "guest_abi.js", "guest_pdf_host.js", "guest_module_bootstrap.js",
               "pdf.mjs", "pdf.worker.mjs", "xlsx.full.min.js", "stdlib.js"]
GUEST_ASSETS = {name: "../../../assets/agent_code/" + name for name in GUEST_NAMES[4:]}
SAFE_IMPORTS = {
    ("env", "ub_control_checkpoint"), ("env", "ub_emit_rpc"),
    ("env", "__assert_fail"), ("env", "_abort_js"),
    ("env", "__handle_stack_overflow"),
    ("env", "_tzset_js"), ("env", "_localtime_js"),
    ("env", "emscripten_get_now"), ("env", "emscripten_date_now"),
    ("env", "emscripten_resize_heap"), ("env", "emscripten_notify_memory_growth"),
    ("env", "setTempRet0"), ("env", "getTempRet0"),
    ("wasi_snapshot_preview1", "fd_write"),
    ("wasi_snapshot_preview1", "fd_close"),
    ("wasi_snapshot_preview1", "fd_seek"),
    ("wasi_snapshot_preview1", "clock_time_get"),
}


def sha(path):
    h = hashlib.sha256()
    with Path(path).open("rb") as stream:
        for chunk in iter(lambda: stream.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def manifest(name):
    return json.loads((ROOT / name).read_text())


def verify_source(root=ROOT, asset_root=None):
    source = json.loads((root / "source_manifest.json").read_text())
    vendor = root / source["vendorDirectory"]
    actual = {p.name for p in vendor.iterdir() if p.is_file()}
    if actual != set(source["files"]):
        raise ValueError("vendor inventory mismatch")
    for name, entry in source["files"].items():
        path = vendor / name
        if path.is_symlink() or path.stat().st_size != entry["bytes"] or sha(path) != entry["sha256"]:
            raise ValueError("vendor source mismatch")
    for name, expected in source["ownedBuildInputs"].items():
        path = root / name
        if path.is_symlink() or sha(path) != expected:
            raise ValueError("owned build input mismatch")
    registry = source.get("guestRegistry", [])
    if [entry.get("name") for entry in registry] != GUEST_NAMES:
        raise ValueError("guest registry exact names/order mismatch")
    asset_root = Path(asset_root) if asset_root is not None else ROOT.parents[2]
    for entry in registry:
        name = entry["name"]
        expected_path = GUEST_ASSETS.get(name, name)
        if entry.get("path") != expected_path:
            raise ValueError("guest registry path mismatch")
        path = asset_root / "assets/agent_code" / name if name in GUEST_ASSETS else root / name
        if path.is_symlink() or not path.is_file() or path.stat().st_size != entry["bytes"] or sha(path) != entry["sha256"]:
            raise ValueError("guest module source mismatch")
    if source.get("guestProfileDigest") != guest_profile_digest(registry):
        raise ValueError("guest profile digest mismatch")
    return source


def guest_profile_digest(registry):
    proof = [{"name": entry["name"], "bytes": entry["bytes"], "sha256": entry["sha256"]} for entry in registry]
    return hashlib.sha256(json.dumps(proof, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def write_guest_header(source, output):
    """Detached compile input: actual exact reviewed names/lengths/digests."""
    registry = source["guestRegistry"]
    lines = ["/* Generated detached from reviewed source manifest; no app activation. */",
             "#define UB_MODULE_COUNT 8", "#define UB_GUEST_PROFILE_DIGEST " + json.dumps(source["guestProfileDigest"]),
             "static const struct { const char *name; size_t length; uint8_t digest[32]; } ub_module_pins[UB_MODULE_COUNT] = {"]
    for entry in registry:
        digest = ",".join("0x" + entry["sha256"][i:i+2] for i in range(0, 64, 2))
        lines.append("  {" + json.dumps(entry["name"]) + "," + str(entry["bytes"]) + ",{" + digest + "}},")
    lines.append("};")
    (output / "guest_module_pins.h").write_text("\n".join(lines) + "\n")
    (output / "guest_profile.json").write_text(json.dumps({"version": 1, "digest": source["guestProfileDigest"],
                                                        "modules": registry}, indent=2) + "\n")


def verify_archive(path, expected):
    path = Path(path)
    if path.is_symlink() or not path.is_file() or path.stat().st_size != expected["bytes"] or sha(path) != expected["SHA256"]:
        raise ValueError("immutable compiler archive mismatch")


def verify_toolchain(root, archive, expected):
    """Compare actual detached installation against the pinned archive, no extract.

    Caller must prepare it in a separately authorized owned directory. All archive
    regular files/symlinks are checked, not merely the emcc launcher.
    """
    root = Path(root).resolve()
    verify_archive(archive, expected["archive"])
    count = total = 0
    prefix = None
    verified = {}
    with tarfile.open(archive, "r|xz") as bundle:
        for item in bundle:
            name = PurePosixPath(item.name)
            if name.is_absolute() or ".." in name.parts:
                raise ValueError("compiler archive path refused")
            parts = name.parts
            if not parts:
                continue
            if prefix is None:
                prefix = parts[0]
            if parts[0] != prefix:
                raise ValueError("compiler archive root mismatch")
            path = root.joinpath(*parts[1:])
            if item.isdir():
                continue
            count += 1
            if count > 100000:
                raise ValueError("compiler archive entry bound")
            if item.issym():
                if not path.is_symlink() or str(path.readlink()) != item.linkname or not path.resolve().is_relative_to(root):
                    raise ValueError("compiler link mismatch")
                verified[str(path.relative_to(root))] = "symlink:" + item.linkname
                continue
            if not item.isfile() or not path.is_file() or path.is_symlink() or not path.resolve().is_relative_to(root):
                raise ValueError("compiler file type mismatch")
            total += item.size
            if total > 3 * 1024**3 or item.size != path.stat().st_size:
                raise ValueError("compiler unpacked bound")
            content = bundle.extractfile(item)
            h = hashlib.sha256()
            for chunk in iter(lambda: content.read(65536), b""):
                h.update(chunk)
            digest = h.hexdigest()
            if sha(path) != digest:
                raise ValueError("compiler file mismatch")
            verified[str(path.relative_to(root))] = digest
    actual_paths = {str(p.relative_to(root)) for p in root.rglob("*") if p.is_file() or p.is_symlink()}
    if actual_paths != set(verified):
        raise ValueError("unexpected compiler installation files")
    if not verified or sha(root / expected["asyncRuntimeRelativePath"]) != expected["asyncRuntimeSHA256"]:
        raise ValueError("Asyncify runtime mismatch")
    return verified


def read_uleb(data, cursor, maximum=0xffffffff):
    value = 0
    for shift in range(0, 35, 7):
        if cursor >= len(data):
            raise ValueError("truncated wasm integer")
        byte = data[cursor]
        cursor += 1
        value |= (byte & 127) << shift
        if not byte & 128:
            if value > maximum:
                raise ValueError("wasm integer overflow")
            return value, cursor
    raise ValueError("wasm integer overflow")


def wasm_name(data, cursor):
    length, cursor = read_uleb(data, cursor, 1024)
    end = cursor + length
    if end > len(data):
        raise ValueError("truncated wasm name")
    return data[cursor:end].decode("utf-8", "strict"), end


def wasm_contract(data):
    if len(data) > MAX_ARTIFACT or data[:8] != b"\0asm\x01\0\0\0":
        raise ValueError("invalid wasm artifact")
    cursor = 8
    imports, memories, exports = [], [], []
    seen = set()
    while cursor < len(data):
        section = data[cursor]
        cursor += 1
        size, cursor = read_uleb(data, cursor, MAX_ARTIFACT)
        end = cursor + size
        if end > len(data) or section > 13 or (section and section in seen):
            raise ValueError("invalid wasm section")
        seen.add(section)
        payload = data[cursor:end]
        cursor = end
        index = 0
        if section in (2, 5, 7):
            count, index = read_uleb(payload, index, 4096)
            for _ in range(count):
                if section == 2:
                    module, index = wasm_name(payload, index)
                    name, index = wasm_name(payload, index)
                    if index >= len(payload) or payload[index] != 0 or (module, name) not in SAFE_IMPORTS:
                        raise ValueError("unreviewed wasm import")
                    index += 1
                    _, index = read_uleb(payload, index)
                    imports.append((module, name))
                elif section == 5:
                    if index >= len(payload) or payload[index] != 1:
                        raise ValueError("unbounded or shared wasm memory")
                    index += 1
                    minimum, index = read_uleb(payload, index)
                    maximum, index = read_uleb(payload, index)
                    if minimum > maximum or maximum * 65536 > MAX_WASM:
                        raise ValueError("wasm memory bound")
                    memories.append({"initialPages": minimum, "maximumPages": maximum})
                else:
                    name, index = wasm_name(payload, index)
                    if index >= len(payload):
                        raise ValueError("truncated wasm export")
                    kind = payload[index]
                    index += 1
                    _, index = read_uleb(payload, index)
                    exports.append({"name": name, "kind": kind})
            if index != len(payload):
                raise ValueError("wasm section tail")
    if len(memories) != 1:
        raise ValueError("exact one owned linear memory required")
    names = {item["name"] for item in exports}
    if not set(EXPORTS).issubset(names):
        raise ValueError("owned ABI missing")
    return {"imports": imports, "memory": memories[0], "exports": exports}


def flags():
    return ["-O2", "-D_GNU_SOURCE", '-DCONFIG_VERSION="2026-06-04"',
            "-sASYNCIFY=1", "-sASYNCIFY_IMPORTS=['ub_control_checkpoint']",
            "-sASYNCIFY_IGNORE_INDIRECT=0", "-sASYNCIFY_STACK_SIZE=1048576",
            "-sSTACK_SIZE=1048576", "-sINITIAL_MEMORY=33554432",
            "-sMAXIMUM_MEMORY=268435456", "-sALLOW_MEMORY_GROWTH=1",
            "-sFILESYSTEM=0", "-sDYNAMIC_EXECUTION=0", "-sMODULARIZE=1",
            "-sEXPORT_ES6=1", "-sENVIRONMENT=web,worker,node", "-sASSERTIONS=2",
            "-sEXPORTED_FUNCTIONS=" + json.dumps(["_" + x for x in EXPORTS]),
            '-sEXPORTED_RUNTIME_METHODS=["ccall","UTF8ToString","HEAPU8"]',
            "--no-entry", "--js-library", str(ROOT / "asyncify_control.js")]


def prefix_maps(source_root, toolchain_root, output):
    """Keep host paths out of __FILE__ assertion strings and debug metadata.

    The output root is remapped too: it holds the generated pin header and is
    the compiler's working directory, so it can reach debug compilation paths.
    """
    roots = [(source_root, "/src/unboundchat"), (toolchain_root, "/toolchain"), (output, "/output")]
    return [f"-f{kind}-prefix-map={root}={target}" for root, target in roots for kind in ("file", "debug")]


def available():
    return int(next(line.split()[1] for line in Path("/proc/meminfo").read_text().splitlines() if line.startswith("MemAvailable:"))) * 1024


def require_build_scope():
    group = next(line.split(":", 2)[2] for line in Path("/proc/self/cgroup").read_text().splitlines() if line.startswith("0::"))
    path = Path("/sys/fs/cgroup") / group.lstrip("/")
    values = {name: (path / name).read_text().strip() for name in ["memory.max", "memory.swap.max", "pids.max"]}
    if values != {"memory.max": str(SIX_GIB), "memory.swap.max": "0", "pids.max": "512"} or available() < RESERVE:
        raise RuntimeError("finite owned build scope required")
    return {"group": group, "caps": values}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--build", action="store_true")
    parser.add_argument("--toolchain-root", type=Path)
    parser.add_argument("--toolchain-archive", type=Path)
    parser.add_argument("--node", type=Path)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    source = verify_source()
    if not args.build:
        print(json.dumps({"sourceVerified": True, "compiled": False}))
        return
    if not all([args.toolchain_root, args.toolchain_archive, args.node, args.output]):
        parser.error("build requires all explicit owned inputs")
    start = time.monotonic()
    scope = require_build_scope()
    toolchain = manifest("toolchain_manifest.json")
    installed = verify_toolchain(args.toolchain_root, args.toolchain_archive, toolchain)
    if args.node.is_symlink() or sha(args.node) != toolchain["nodeBinarySHA256"]:
        raise ValueError("Node binary mismatch")
    output = args.output.resolve(strict=False)
    if output.exists() or output.is_relative_to(ROOT.parents[3]):
        raise ValueError("output must be a new detached directory")
    output.mkdir(mode=0o700, parents=True)
    compiler = args.toolchain_root.resolve() / "emscripten/emcc.py"
    config = output / "emscripten.config"
    config.write_text("\n".join([
        "LLVM_ROOT=" + repr(str(args.toolchain_root.resolve() / "bin")),
        "BINARYEN_ROOT=" + repr(str(args.toolchain_root.resolve())),
        "NODE_JS=" + repr(str(args.node.resolve())),
        "EMSCRIPTEN_ROOT=" + repr(str(compiler.parent)),
        "CACHE=" + repr(str(output / "cache")),
    ]) + "\n")
    # The pinned emcc shell uses -E for nested system-library compilers, so
    # an environment-only bytecode flag cannot protect immutable source bytes.
    python_launcher = output / "python-no-bytecode"
    python_launcher.write_text('#!/bin/sh\nexec /usr/bin/python3 -B "$@"\n')
    python_launcher.chmod(0o700)
    env = {"PYTHON": str(python_launcher), "PATH": "/usr/bin:/bin", "LANG": "C.UTF-8", "EM_CONFIG": str(config),
           "EM_CACHE": str(output / "cache"), "EMCC_CORES": "2", "TMPDIR": str(output),
           "PYTHONDONTWRITEBYTECODE": "1"}
    write_guest_header(source, output)
    command = ["/usr/bin/python3", "-B", str(compiler), *flags(),
               *prefix_maps(ROOT.parents[2], args.toolchain_root.resolve(), output),
               "-I", str(output),
               "-I", str(ROOT / source["vendorDirectory"]),
               *[str(ROOT / source["vendorDirectory"] / p) for p in source["coreSources"]],
               str(ROOT / "owned_runtime.c"), "-o", str(output / "owned_runtime.mjs")]
    with (output / "compile.log").open("xb") as log:
        process = subprocess.Popen(command, env=env, cwd=output, stdout=log, stderr=subprocess.STDOUT)
        violation = None
        try:
            while process.poll() is None:
                if available() < RESERVE or time.monotonic() - start > 540:
                    violation = "host_reserve_or_finite_build_deadline"
                    process.terminate()
                    break
                time.sleep(.1)
            try:
                code = process.wait(timeout=15)
            except subprocess.TimeoutExpired:
                process.kill()
                code = process.wait()
                violation = "compiler_join_after_kill"
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
    receipt = {"scope": scope, "compilerExit": code, "violation": violation,
               "command": command, "seconds": round(time.monotonic() - start, 3),
               "actualInstalledToolchainHashes": installed,
               "appAssetsChanged": False, "activated": False,
               "descendantRetirementRequiresExactScopeController": True}
    validation_failure = None
    if code == 0 and violation is None:
        try:
            artifact = output / "owned_runtime.wasm"
            receipt["wasmContract"] = wasm_contract(artifact.read_bytes())
            receipt["artifactSHA256"] = {p.name: sha(p) for p in [artifact, output / "owned_runtime.mjs"]}
            verify_source()
        except Exception as error:
            validation_failure = type(error).__name__ + ": " + str(error)
    receipt["validationFailure"] = validation_failure
    (output / "build_receipt.json").write_text(json.dumps(receipt, indent=2) + "\n")
    if code != 0 or violation is not None or validation_failure is not None:
        raise RuntimeError("actual compiler failure retained")
    print(json.dumps({"built": True, "activated": False, "receipt": str(output / "build_receipt.json")}))


if __name__ == "__main__":
    main()
