"""Build-contract regressions. No compiler/network/SDK/provider invocation."""
import importlib.util
from pathlib import Path
import shutil
import tempfile
import unittest

spec = importlib.util.spec_from_file_location("owned_quickjs_build", Path(__file__).with_name("build.py"))
build = importlib.util.module_from_spec(spec)
spec.loader.exec_module(build)


def leb(value):
    result = bytearray()
    while True:
        byte = value & 127
        value >>= 7
        result.append(byte | (128 if value else 0))
        if not value:
            return bytes(result)


def name(text):
    raw = text.encode()
    return leb(len(raw)) + raw


def section(kind, raw):
    return bytes([kind]) + leb(len(raw)) + raw


def artifact(imports=(), memory_flags=1, maximum=4096, missing_export=False):
    data = b"\0asm\x01\0\0\0"
    if imports:
        raw = leb(len(imports)) + b"".join(name(m) + name(n) + b"\0\0" for m, n in imports)
        data += section(2, raw)
    raw = b"\x01" + bytes([memory_flags]) + leb(512)
    if memory_flags & 1:
        raw += leb(maximum)
    data += section(5, raw)
    exports = build.EXPORTS[:-1] if missing_export else build.EXPORTS
    data += section(7, leb(len(exports)) + b"".join(name(n) + b"\0" + leb(i) for i, n in enumerate(exports)))
    return data


class BuildContract(unittest.TestCase):
    def test_all_exact_vendor_and_owned_source_pins(self):
        actual = build.verify_source()
        self.assertEqual(len(actual["files"]), 17)
        self.assertEqual(actual["quickjsVersion"], "2026-06-04")
        self.assertNotIn("quickjs-libc.c", actual["coreSources"])

    def test_same_size_tampered_vendor_refuses(self):
        with tempfile.TemporaryDirectory() as directory:
            copied = Path(directory) / "source"
            shutil.copytree(build.ROOT, copied)
            target = copied / "vendor/quickjs-2026-06-04/quickjs.c"
            raw = target.read_bytes()
            target.write_bytes(bytes([raw[0] ^ 1]) + raw[1:])
            with self.assertRaisesRegex(ValueError, "vendor source mismatch"):
                build.verify_source(copied)

    def test_extra_vendor_module_refuses(self):
        with tempfile.TemporaryDirectory() as directory:
            copied = Path(directory) / "source"
            shutil.copytree(build.ROOT, copied)
            (copied / "vendor/quickjs-2026-06-04/quickjs-libc.c").write_text("not admitted")
            with self.assertRaisesRegex(ValueError, "inventory mismatch"):
                build.verify_source(copied)

    def test_owned_hook_tampering_refuses_before_compiler(self):
        with tempfile.TemporaryDirectory() as directory:
            copied = Path(directory) / "source"
            shutil.copytree(build.ROOT, copied)
            with (copied / "asyncify_control.js").open("a") as output:
                output.write("\nchanged\n")
            with self.assertRaisesRegex(ValueError, "owned build input mismatch"):
                build.verify_source(copied)

    def test_tampered_guest_shim_refuses_before_compile(self):
        with tempfile.TemporaryDirectory() as directory:
            copied = Path(directory) / "source"
            shutil.copytree(build.ROOT, copied)
            target = copied / "guest_abi.js"
            raw = target.read_bytes()
            target.write_bytes(bytes([raw[0] ^ 1]) + raw[1:])
            with self.assertRaisesRegex(ValueError, "owned build input mismatch|guest module source mismatch"):
                build.verify_source(copied)

    def test_original_library_same_size_tamper_refuses(self):
        with tempfile.TemporaryDirectory() as directory:
            assets = Path(directory) / "assets/agent_code"
            assets.mkdir(parents=True)
            for name in build.GUEST_NAMES[4:]:
                shutil.copyfile(build.ROOT.parents[2] / "assets/agent_code" / name, assets / name)
            target = assets / "xlsx.full.min.js"
            raw = target.read_bytes()
            target.write_bytes(bytes([raw[0] ^ 1]) + raw[1:])
            with self.assertRaisesRegex(ValueError, "guest module source mismatch"):
                build.verify_source(asset_root=Path(directory))

    def test_unknown_module_and_mismatched_profile_refuse(self):
        import json
        for change in ("unknown", "digest"):
            with self.subTest(change=change), tempfile.TemporaryDirectory() as directory:
                copied = Path(directory) / "source"
                shutil.copytree(build.ROOT, copied)
                path = copied / "source_manifest.json"
                source = json.loads(path.read_text())
                if change == "unknown":
                    source["guestRegistry"][0]["name"] = "network.js"
                else:
                    source["guestProfileDigest"] = "0" * 64
                path.write_text(json.dumps(source))
                with self.assertRaisesRegex(ValueError, "guest registry|guest profile"):
                    build.verify_source(copied)

    def test_header_is_detached_and_pins_original_full_library_bytes(self):
        source = build.verify_source()
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            build.write_guest_header(source, output)
            header = (output / "guest_module_pins.h").read_text()
            self.assertIn(source["guestProfileDigest"], header)
            self.assertIn('"pdf.worker.mjs",2186232', header)
            self.assertEqual({path.name for path in output.iterdir()}, {"guest_module_pins.h", "guest_profile.json"})

    def test_immutable_archive_size_and_digest_both_required(self):
        with tempfile.TemporaryDirectory() as directory:
            archive = Path(directory) / "archive"
            archive.write_bytes(b"abcd")
            accepted = {"bytes": 4, "SHA256": build.sha(archive)}
            build.verify_archive(archive, accepted)
            archive.write_bytes(b"abce")
            with self.assertRaisesRegex(ValueError, "archive mismatch"):
                build.verify_archive(archive, accepted)

    def test_finite_nonshared_memory_and_owned_abi(self):
        proof = build.wasm_contract(artifact(imports=[("env", "ub_control_checkpoint")]))
        self.assertEqual(proof["memory"]["maximumPages"], 4096)
        self.assertEqual(proof["imports"], [("env", "ub_control_checkpoint")])

    def test_unbounded_shared_and_oversize_memory_refuse(self):
        for flags, maximum in [(0, 4096), (3, 4096), (1, 4097)]:
            with self.subTest(flags=flags, maximum=maximum):
                with self.assertRaises(ValueError):
                    build.wasm_contract(artifact(memory_flags=flags, maximum=maximum))

    def test_ambient_filesystem_network_and_missing_abi_refuse(self):
        for imported in [("wasi_snapshot_preview1", "path_open"), ("env", "fetch"), ("env", "eval")]:
            with self.assertRaisesRegex(ValueError, "unreviewed wasm import"):
                build.wasm_contract(artifact(imports=[imported]))
        with self.assertRaisesRegex(ValueError, "ABI missing"):
            build.wasm_contract(artifact(missing_export=True))

    def test_truncated_lengths_and_wrong_artifact_refuse(self):
        for raw in [b"bad", artifact()[:-1], b"\0asm\x01\0\0\0\x05\xff\xff\xff\xff\xff"]:
            with self.assertRaises(ValueError):
                build.wasm_contract(raw)

    def test_asyncify_preserves_indirect_interrupt_and_no_outer_eval(self):
        settings = build.flags()
        self.assertIn("-sASYNCIFY=1", settings)
        self.assertIn("-sASYNCIFY_IGNORE_INDIRECT=0", settings)
        self.assertIn("-sDYNAMIC_EXECUTION=0", settings)
        self.assertIn("-sFILESYSTEM=0", settings)
        self.assertFalse(any("JSPI" in flag or "ASYNCIFY_ONLY" in flag or "ASYNCIFY_REMOVE" in flag for flag in settings))

    def test_every_host_build_root_is_remapped_for_file_and_debug_paths(self):
        maps = build.prefix_maps(Path("/host/source"), Path("/host/toolchain"), Path("/host/output"))
        for kind in ("file", "debug"):
            self.assertIn(f"-f{kind}-prefix-map=/host/source=/src/unboundchat", maps)
            self.assertIn(f"-f{kind}-prefix-map=/host/toolchain=/toolchain", maps)
            self.assertIn(f"-f{kind}-prefix-map=/host/output=/output", maps)
        self.assertEqual(len(maps), 6)


if __name__ == "__main__":
    unittest.main()
