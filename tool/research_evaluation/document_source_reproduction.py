# SPDX-License-Identifier: MIT
"""Fixed complete-source preprocessing; does not grant runtime or model credit.

PDF tool authority belongs to the operator, never to a task manifest. Receipts
prove complete byte reproduction only. Poppler layout is not PDF.js output.
"""
from dataclasses import dataclass
import hashlib
import io
import os
from pathlib import Path
import subprocess
import struct
import zlib
import tempfile
import xml.etree.ElementTree as ET
import zipfile

from source_representation import source_text_v1

INDIVIDUAL_BYTES = 8 * 1024 * 1024
UNIQUE_BYTES = 32 * 1024 * 1024
ARCHIVE_BYTES = 16 * 1024 * 1024
RECIPES = frozenset({
    'html_source_text_v1_strict_utf8', 'pdf_poppler_layout_full_utf8',
    'ods_unique_content_xml', 'xml_adjacent_element_lf',
    'xml_crlf_to_lf', 'pdf_text_splitlines_lf',
})


class ReproductionError(ValueError):
    """Sanitized preprocessing rejection; never includes source content."""


def _sha(data):
    return hashlib.sha256(data).hexdigest()


def validate_unique_bytes(values):
    """Bound each complete byte stream and the sum of unique identities."""
    unique = {}
    for data in values:
        if not isinstance(data, bytes) or len(data) > INDIVIDUAL_BYTES:
            raise ReproductionError('individual_source_limit')
        unique[_sha(data)] = len(data)
    if sum(unique.values()) > UNIQUE_BYTES:
        raise ReproductionError('unique_source_limit')
    return sum(unique.values())


@dataclass(frozen=True)
class ApprovedPdfTool:
    """Operator-reviewed executable, exact version response and executable SHA.

    Construct outside task ingestion; tasks cannot choose commands or options.
    Authority is a reviewed receipt identifier, not a self-authorizing manifest.
    """
    executable: Path
    executable_sha256: str
    version_response: str
    operator_authority_receipt: str

    def validate(self):
        p = self.executable
        if not self.operator_authority_receipt or not p.is_absolute():
            raise ReproductionError('pdf_operator_authority_required')
        if p.is_symlink() or not p.is_file() or not os.access(p, os.X_OK):
            raise ReproductionError('pdf_tool_not_regular_executable')
        if _sha(p.read_bytes()) != self.executable_sha256:
            raise ReproductionError('pdf_tool_identity_changed')
        try:
            result = subprocess.run([str(p), '-v'], capture_output=True,
                                    timeout=5, check=True)
        except (OSError, subprocess.SubprocessError) as error:
            raise ReproductionError('pdf_tool_version_failed') from error
        if result.stderr.decode('utf-8', errors='strict').strip() != self.version_response:
            raise ReproductionError('pdf_tool_version_changed')


def _pdf_limits():
    import resource
    resource.setrlimit(resource.RLIMIT_FSIZE, (INDIVIDUAL_BYTES, INDIVIDUAL_BYTES))
    resource.setrlimit(resource.RLIMIT_CPU, (15, 15))


def _pdf(parent, tool):
    if os.name != 'posix':
        raise ReproductionError('pdf_pinned_posix_environment_required')
    if tool is None:
        raise ReproductionError('pdf_operator_authority_required')
    tool.validate()
    if not parent.startswith(b'%PDF-'):
        raise ReproductionError('pdf_invalid_signature')
    # Conservative admission: encryption dictionaries are rejected even if an
    # empty password would permit extraction. No password is ever supplied.
    if b'/Encrypt' in parent:
        raise ReproductionError('pdf_encrypted_or_ambiguous')
    with tempfile.TemporaryDirectory(prefix='document-reproduction-') as directory:
        source, output = Path(directory) / 'source.pdf', Path(directory) / 'full.txt'
        source.write_bytes(parent)
        source.chmod(0o600)
        try:
            result = subprocess.run(
                [str(tool.executable), '-layout', '-enc', 'UTF-8', str(source), str(output)],
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                timeout=20, check=False, preexec_fn=_pdf_limits)
        except (OSError, subprocess.SubprocessError) as error:
            raise ReproductionError('pdf_extraction_failed') from error
        # Recheck operator-reviewed identity after extraction before issuing a
        # receipt. This detects observed replacement, not an ABA-proof sandbox.
        tool.validate()
        if result.returncode != 0 or not output.is_file():
            raise ReproductionError('pdf_extraction_failed')
        if output.stat().st_size > INDIVIDUAL_BYTES:
            raise ReproductionError('individual_source_limit')
        data = output.read_bytes()
        if not data.decode('utf-8', errors='strict').strip():
            raise ReproductionError('pdf_empty_text_layer')
        return data


def _ods(parent):
    try:
        with zipfile.ZipFile(io.BytesIO(parent)) as archive:
            entries = archive.infolist()
            if any(i.flag_bits & 1 for i in entries):
                raise ReproductionError('archive_encrypted')
            if sum(i.file_size for i in entries) > ARCHIVE_BYTES:
                raise ReproductionError('archive_expansion_limit')
            selected = [i for i in entries if i.filename == 'content.xml']
            if len(selected) != 1:
                raise ReproductionError('archive_content_xml_not_unique')
            if selected[0].file_size > INDIVIDUAL_BYTES:
                raise ReproductionError('individual_source_limit')
            entry = selected[0]
            if entry.compress_type not in {zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED}:
                raise ReproductionError('archive_unsupported_compression')
            offset = entry.header_offset
            if parent[offset:offset + 4] != b'PK\x03\x04':
                raise ReproductionError('archive_invalid')
            name_size, extra_size = struct.unpack_from('<HH', parent, offset + 26)
            start = offset + 30 + name_size + extra_size
            compressed = parent[start:start + entry.compress_size]
            if len(compressed) != entry.compress_size:
                raise ReproductionError('archive_invalid')
            if entry.compress_type == zipfile.ZIP_DEFLATED:
                decoder = zlib.decompressobj(-15)
                actual = decoder.decompress(compressed, INDIVIDUAL_BYTES + 1)
                if len(actual) > INDIVIDUAL_BYTES:
                    raise ReproductionError('individual_source_limit')
                if not decoder.eof or decoder.unused_data:
                    raise ReproductionError('archive_invalid')
            else:
                actual = compressed
            if len(actual) != entry.file_size:
                raise ReproductionError('archive_member_size_mismatch')
            with archive.open(selected[0]) as member:
                data = member.read(INDIVIDUAL_BYTES + 1)
                if len(data) > INDIVIDUAL_BYTES:
                    raise ReproductionError('individual_source_limit')
                if member.read(1):
                    raise ReproductionError('individual_source_limit')
            if len(data) != selected[0].file_size:
                raise ReproductionError('archive_member_size_mismatch')
            ET.fromstring(data)
            return data
    except (zipfile.BadZipFile, RuntimeError, NotImplementedError, EOFError, struct.error, zlib.error, ET.ParseError, OSError) as error:
        raise ReproductionError('archive_invalid') from error


def reproduce(recipe, parent, *, expected_parent_sha256,
              expected_output_sha256, pdf_tool=None):
    """Reproduce the full fixed recipe, then verify its complete expected SHA.

    Expected hashes identify approved immutable bytes; they do not replace
    reproduction. No output is returned on partial/mismatched evidence.
    """
    if recipe not in RECIPES:
        raise ReproductionError('unknown_recipe')
    validate_unique_bytes([parent])
    if _sha(parent) != expected_parent_sha256:
        raise ReproductionError('parent_identity_changed')
    try:
        if recipe == 'html_source_text_v1_strict_utf8':
            output = source_text_v1(parent.decode('utf-8', errors='strict')).encode('utf-8')
        elif recipe == 'pdf_poppler_layout_full_utf8':
            output = _pdf(parent, pdf_tool)
        elif recipe == 'ods_unique_content_xml':
            output = _ods(parent)
        elif recipe == 'xml_adjacent_element_lf':
            ET.fromstring(parent)
            output = parent.replace(b'><', b'>\n<')
        elif recipe == 'xml_crlf_to_lf':
            ET.fromstring(parent)
            output = parent.replace(b'\r\n', b'\n')
        else:
            output = ('\n'.join(parent.decode('utf-8', errors='strict').splitlines()) + '\n').encode('utf-8')
    except (UnicodeError, ET.ParseError) as error:
        raise ReproductionError('representation_invalid') from error
    validate_unique_bytes([output])
    if _sha(output) != expected_output_sha256:
        raise ReproductionError('complete_output_identity_mismatch')
    receipt = {'recipe': recipe, 'recipe_version': 1, 'parent_sha256': _sha(parent),
               'parent_bytes': len(parent), 'output_sha256': _sha(output),
               'output_bytes': len(output), 'full_source': True,
               'evidence_scope': 'complete_byte_preprocessing_only'}
    if recipe == 'pdf_poppler_layout_full_utf8':
        receipt['pdf_tool_sha256'] = pdf_tool.executable_sha256
        receipt['pdf_tool_version'] = pdf_tool.version_response
        receipt['operator_authority_receipt'] = pdf_tool.operator_authority_receipt
    return output, receipt


def reproduce_all(requests, *, pdf_tool=None):
    """Validate both unique parent and output inventories, returning atomically.

    Callers must join these approved identities to original URLs/seed paths.
    This method grants no source-route, permission or consumer authority.
    """
    items = list(requests)
    fields = {'recipe', 'parent', 'expected_parent_sha256', 'expected_output_sha256'}
    if any(not isinstance(item, dict) or set(item) != fields for item in items):
        raise ReproductionError('invalid_reproduction_request')
    validate_unique_bytes(item['parent'] for item in items)
    results = [reproduce(**item, pdf_tool=pdf_tool) for item in items]
    validate_unique_bytes(result[0] for result in results)
    return results
