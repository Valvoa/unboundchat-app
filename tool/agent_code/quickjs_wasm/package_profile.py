# SPDX-License-Identifier: MIT
"""Publish the reviewed offline guest profile; never compile or resolve tools."""
import argparse
import hashlib
import json
from pathlib import Path

PROFILE = "37176bbf8d957652e22bdfe0525fdd9859d12d1e78b18e2d1e368d3fac589be6"
ARTIFACTS = {
    "owned_runtime.wasm": "13607dbf3e8d36077bba017c594906f862c73de93848c6747ab4dcaa937106e4",
    "owned_runtime.mjs": "6e2b2d5c27bc99fad49b191181329ba9616fa395402fdb422e51d7f1aead13c9",
}
SOURCES = ["owned_worker_adapter.mjs", "owned_job_coordinator.mjs",
           "guest_abi.js", "guest_streams.js", "guest_pdf_host.js",
           "guest_module_bootstrap.js"]
MAX_PACKAGE = 16 * 1024 * 1024
BOOTSTRAP_SHA256 = "d21c44a341915abb7287fefa173dbf21d2b1016daed3b677a2ee8d0e0f577e58"
SOURCE_MANIFEST_SHA256 = "11fbf8199c385a17ce87b0a8b2a2be679da5c860c6b5d4add9f84e34cf882c8c"


def digest(data):
    return hashlib.sha256(data).hexdigest()


def read_bounded(path, maximum=MAX_PACKAGE):
    path = Path(path)
    if path.is_symlink():
        raise ValueError("input_link_refused")
    with path.open("rb") as stream:
        data = stream.read(maximum + 1)
    if len(data) > maximum:
        raise ValueError("input_byte_bound")
    return data


def package(module, artifact, destination, bootstrap):
    """Verify every input before publishing into a fresh detached candidate."""
    module, artifact, destination = map(Path, (module, artifact, destination))
    manifest_bytes = read_bounded(module / "source_manifest.json", 65536)
    if digest(manifest_bytes) != SOURCE_MANIFEST_SHA256:
        raise ValueError("source_manifest_integrity_refused")
    manifest = json.loads(manifest_bytes)
    profile = json.loads(read_bounded(artifact / "guest_profile.json", 65536))
    if manifest["guestProfileDigest"] != PROFILE or profile["digest"] != PROFILE:
        raise ValueError("reviewed_profile_refused")
    if profile["modules"] != manifest["guestRegistry"]:
        raise ValueError("reviewed_registry_refused")
    contents = {}
    for name, expected in ARTIFACTS.items():
        path = artifact / name
        if path.is_symlink():
            raise ValueError("artifact_link_refused")
        data = read_bounded(path)
        if len(data) > MAX_PACKAGE or digest(data) != expected:
            raise ValueError("artifact_integrity_refused")
        contents[name] = data
    for name in SOURCES:
        path = module / name
        if path.is_symlink():
            raise ValueError("source_link_refused")
        data = read_bounded(path)
        expected = manifest["ownedBuildInputs"].get(name)
        # The already-qualified job coordinator belongs to the foundation.
        if name == "owned_job_coordinator.mjs":
            expected = "73f23d400da97222e5896e5d1bcc0fa5009a3978952845bc7587cd5b90dc23f2"
        if digest(data) != expected:
            raise ValueError("source_integrity_refused")
        contents[name] = data
    bootstrap = Path(bootstrap)
    if bootstrap.is_symlink():
        raise ValueError("bootstrap_link_refused")
    contents["worker_bootstrap.mjs"] = read_bounded(bootstrap)
    if digest(contents["worker_bootstrap.mjs"]) != BOOTSTRAP_SHA256:
        raise ValueError("bootstrap_integrity_refused")
    registry = []
    for entry in manifest["guestRegistry"]:
        path = (module / entry["path"]).resolve()
        data = read_bounded(path, 5 * 1024 * 1024)
        if len(data) != entry["bytes"] or digest(data) != entry["sha256"]:
            raise ValueError("original_library_integrity_refused")
        registry.append({"name": entry["name"], "bytes": len(data),
                         "sha256": digest(data),
                         "asset": "assets/agent_code/" + entry["name"]
                         if entry["name"] in ["pdf.mjs", "pdf.worker.mjs", "xlsx.full.min.js", "stdlib.js"]
                         else "assets/agent_code/quickjs/" + entry["name"]})
    if sum(map(len, contents.values())) > MAX_PACKAGE:
        raise ValueError("package_bound")
    proof = {"version": 1, "profile": PROFILE,
             "files": {name: {"bytes": len(data), "sha256": digest(data)}
                       for name, data in sorted(contents.items())},
             "guestRegistry": registry,
             "nativeRetirement": "unqualified", "defaultActivated": False}
    encoded = (json.dumps(proof, sort_keys=True, indent=2) + "\n").encode()
    # No partially verified input is ever installed. The caller owns the fresh
    # candidate and its final composition; existing app assets are never replaced.
    destination.mkdir(parents=True, exist_ok=False)
    for name, data in contents.items():
        with (destination / name).open("xb") as stream:
            stream.write(data)
    (destination / "profile.json").write_bytes(encoded)
    return {"packageManifestSHA256": digest(encoded), "proof": proof}


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--artifact", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--bootstrap", required=True, type=Path)
    options = parser.parse_args()
    print(json.dumps(package(Path(__file__).parent, options.artifact,
                             options.output, options.bootstrap)))
