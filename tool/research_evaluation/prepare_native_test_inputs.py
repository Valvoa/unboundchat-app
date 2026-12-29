#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Verify existing native test inputs before exporting CI paths (no installs)."""
from __future__ import annotations

import argparse
import hashlib
import http.client
import json
import os
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import time

PDF_URL = "https://arxiv.org/pdf/1706.03762v7"
PDF_BYTES = 2_215_244
PDF_SHA256 = "bdfaa68d8984f0dc02beaca527b76f207d99b666d31d1da728ee0728182df697"
MAX_PDF_BYTES = 3 * 1024 * 1024
DOWNLOAD_SECONDS = 30
REPOSITORY_ROOT = Path(__file__).resolve().parents[2]


class InputError(RuntimeError):
    """A prerequisite could not be verified; nothing is exported."""

    def __init__(self, message: str, *, reason: str = "invalid_native_input"):
        super().__init__(message)
        # Only fixed codes from this module may reach exported logs.
        self.reason = reason


def _regular_executable(path: Path) -> Path:
    resolved = path.resolve(strict=True)
    if "snap" in resolved.parts or "snapd" in resolved.parts:
        raise InputError("Snap executables are not supported native inputs", reason="unsupported_snap_executable")
    if not resolved.is_file() or not os.access(resolved, os.X_OK):
        raise InputError("Native executable is missing or not executable", reason="invalid_native_executable")
    return resolved


def resolve_native_paths(repository_root: Path = REPOSITORY_ROOT) -> tuple[Path, Path]:
    candidate = shutil.which("node")
    if candidate is None:
        raise InputError("Node is not available on PATH", reason="missing_node")
    node = _regular_executable(Path(candidate))
    browser_root_value = os.environ.get("PLAYWRIGHT_BROWSERS_PATH")
    if not browser_root_value or browser_root_value == "0":
        raise InputError("Declare PLAYWRIGHT_BROWSERS_PATH for locked Chromium", reason="missing_browser_path")
    browser_root = Path(browser_root_value)
    if not browser_root.is_absolute() or not browser_root.is_dir():
        raise InputError("PLAYWRIGHT_BROWSERS_PATH must be an existing absolute directory", reason="invalid_browser_path")
    browser_root = browser_root.resolve(strict=True)
    module = repository_root / "linux/browser/node_modules/playwright-core/lib/coreBundle.js"
    if not module.is_file():
        raise InputError("Locked Playwright core is not installed", reason="missing_playwright_core")
    result = subprocess.run(
        [str(node), "--input-type=module", "-e",
         "const {registry:{registry}}=await import(process.argv[1]); "
         "const shell=registry.findExecutable('chromium-headless-shell'); "
         "const chromium=registry.findExecutable('chromium'); "
         "if (!shell || !chromium || shell.revision!==chromium.revision) "
         "throw new Error('Locked headless shell revision unavailable'); "
         "console.log(JSON.stringify({name:shell.name,revision:shell.revision,"
         "chromiumRevision:chromium.revision,directory:shell.directory,"
         "executable:shell.executablePath()}));",
         module.resolve(strict=True).as_uri()],
        check=False, capture_output=True, text=True, timeout=15,
    )
    locator = result.stdout.strip()
    if result.returncode != 0 or not locator or "\n" in locator or "\r" in locator:
        raise InputError("Locked Playwright headless shell resolution failed", reason="locked_chromium_resolution_failed")
    try:
        metadata = json.loads(locator)
    except json.JSONDecodeError as error:
        raise InputError("Locked headless shell metadata is invalid", reason="invalid_chromium_metadata") from error
    fields = ["name", "revision", "chromiumRevision", "directory", "executable"]
    if (not isinstance(metadata, dict) or any(
            not isinstance(metadata.get(key), str) or not metadata[key]
            or "\n" in metadata[key] or "\r" in metadata[key] for key in fields)
            or metadata["name"] != "chromium-headless-shell"
            or metadata["revision"] != metadata["chromiumRevision"]):
        raise InputError("Locked headless shell metadata does not match Chromium revision", reason="chromium_revision_mismatch")
    directory = Path(metadata["directory"])
    executable = Path(metadata["executable"])
    if not directory.is_absolute() or not executable.is_absolute():
        raise InputError("Locked headless shell paths must be absolute", reason="invalid_chromium_path")
    try:
        directory = directory.resolve(strict=True)
        chrome = _regular_executable(executable)
    except FileNotFoundError as error:
        raise InputError("Locked headless shell is missing",
                         reason="missing_locked_chromium") from error
    if (directory == browser_root or not directory.is_relative_to(browser_root)
            or not chrome.is_relative_to(directory)):
        raise InputError("Headless shell is outside its declared registry storage", reason="chromium_outside_cache")
    return node, chrome


def verify_pdf_bytes(body: bytes) -> None:
    if (len(body) != PDF_BYTES or not body.startswith(b"%PDF-")
            or hashlib.sha256(body).hexdigest() != PDF_SHA256):
        raise InputError("PDF fixture size, signature or digest does not match", reason="pdf_identity_mismatch")


def read_verified_pdf(path: Path) -> bytes:
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(descriptor, "rb") as handle:
        before = os.fstat(handle.fileno())
        if not stat.S_ISREG(before.st_mode) or before.st_size != PDF_BYTES:
            raise InputError("PDF fixture is not the exact regular file", reason="invalid_pdf_file")
        body = handle.read(MAX_PDF_BYTES + 1)
        after = os.fstat(handle.fileno())
        current = path.stat(follow_symlinks=False)
        identity = lambda entry: (entry.st_dev, entry.st_ino, entry.st_size, entry.st_mtime_ns)
        if identity(before) != identity(after) or identity(after) != identity(current):
            raise InputError("PDF fixture changed during verification", reason="pdf_changed")
    verify_pdf_bytes(body)
    return body


def download_pdf() -> bytes:
    """One exact anonymous HTTPS request; no redirects or rescue route."""
    deadline = time.monotonic() + DOWNLOAD_SECONDS
    connection = http.client.HTTPSConnection("arxiv.org", timeout=10)
    try:
        connection.request("GET", "/pdf/1706.03762v7", headers={
            "User-Agent": "UnboundChat-native-test-inputs/1", "Accept": "application/pdf",
        })
        socket = connection.sock
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise InputError("Official PDF download deadline expired", reason="pdf_download_timeout")
        if socket is not None:
            socket.settimeout(min(10, remaining))
        response = connection.getresponse()
        if response.status != 200:
            raise InputError("Official PDF download returned a non-success status", reason="pdf_http_status")
        length = response.getheader("Content-Length")
        if length is not None and (not length.isdecimal() or int(length) > MAX_PDF_BYTES):
            raise InputError("Official PDF response exceeds its bound", reason="pdf_response_too_large")
        chunks, count = [], 0
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise InputError("Official PDF download deadline expired", reason="pdf_download_timeout")
            if socket is not None:
                socket.settimeout(min(10, remaining))
            chunk = response.read1(min(64 * 1024, MAX_PDF_BYTES + 1 - count))
            if time.monotonic() > deadline:
                raise InputError("Official PDF download deadline expired", reason="pdf_download_timeout")
            if not chunk:
                break
            chunks.append(chunk)
            count += len(chunk)
            if count > MAX_PDF_BYTES:
                raise InputError("Official PDF response exceeds its bound", reason="pdf_response_too_large")
        body = b"".join(chunks)
        verify_pdf_bytes(body)
        return body
    finally:
        connection.close()


def prepare_pdf(cache_root: Path, local_pdf: Path | None = None) -> Path:
    if cache_root.is_symlink() or not cache_root.is_dir():
        raise InputError("Cache root must be an existing directory, not a symlink", reason="invalid_cache_root")
    directory = cache_root.resolve(strict=True) / "unbound-native-test-inputs"
    directory.mkdir(mode=0o700, exist_ok=True)
    if directory.is_symlink() or not directory.is_dir():
        raise InputError("Native input cache directory is not trusted", reason="invalid_cache_directory")
    target = directory / f"arxiv-1706.03762v7-{PDF_SHA256}.pdf"
    if target.exists() or target.is_symlink():
        read_verified_pdf(target)
        return target
    body = read_verified_pdf(local_pdf) if local_pdf is not None else download_pdf()
    verify_pdf_bytes(body)
    temporary = None
    try:
        with tempfile.NamedTemporaryFile(dir=directory, prefix=".pdf-", delete=False) as handle:
            temporary = Path(handle.name)
            os.chmod(temporary, 0o600)
            handle.write(body)
            handle.flush()
            os.fsync(handle.fileno())
        # Atomic no-overwrite publication; a raced file/symlink is never replaced.
        os.link(temporary, target, follow_symlinks=False)
        read_verified_pdf(target)
    finally:
        if temporary is not None:
            temporary.unlink(missing_ok=True)
    return target


def export_inputs(github_env: Path, node: Path, chrome: Path, pdf: Path) -> None:
    # Controlled fixtures must not replace the reviewed installed runtime paths.
    exports = {
        "UNBOUND_RESEARCH_TEST_NODE": str(node),
        "UNBOUND_RESEARCH_TEST_CHROMIUM": str(chrome),
        "UNBOUND_RESEARCH_PDF_FIXTURE": str(pdf),
    }
    if any("\n" in value or "\r" in value for value in exports.values()):
        raise InputError("Native input path cannot contain a newline", reason="invalid_export_path")
    body = "".join(f"{key}={value}\n" for key, value in exports.items()).encode("utf-8")
    descriptor = os.open(github_env, os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW)
    with os.fdopen(descriptor, "wb") as handle:
        if not stat.S_ISREG(os.fstat(handle.fileno()).st_mode):
            raise InputError("GitHub environment destination must be a regular existing file", reason="invalid_export_destination")
        handle.write(body)
        handle.flush()
        os.fsync(handle.fileno())


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cache-root", required=True, type=Path)
    parser.add_argument("--github-env", required=True, type=Path)
    parser.add_argument("--local-pdf", type=Path)
    args = parser.parse_args(argv)
    stage = "native_resolution"
    try:
        node, chrome = resolve_native_paths()
        stage = "pdf_preparation"
        pdf = prepare_pdf(args.cache_root, args.local_pdf)
        stage = "environment_export"
        export_inputs(args.github_env, node, chrome, pdf)
    except (InputError, OSError, subprocess.SubprocessError, http.client.HTTPException) as error:
        if isinstance(error, InputError):
            reason = error.reason
        elif isinstance(error, subprocess.TimeoutExpired):
            reason = "locked_chromium_resolution_timeout"
        elif isinstance(error, PermissionError):
            reason = "permission_denied"
        elif isinstance(error, FileNotFoundError):
            reason = "file_missing"
        elif isinstance(error, TimeoutError):
            reason = "operation_timeout"
        elif isinstance(error, http.client.HTTPException):
            reason = "http_failure"
        elif isinstance(error, subprocess.SubprocessError):
            reason = "subprocess_failure"
        else:
            reason = "io_failure"
        parser.exit(1, "Native test input preparation failed; exports are not qualified. "
                    f"stage={stage} reason={reason}\n")
    print("Verified Node, locked Chromium headless shell and exact PDF test inputs.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
