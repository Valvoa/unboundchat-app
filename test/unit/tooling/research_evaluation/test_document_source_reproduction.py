# SPDX-License-Identifier: MIT
"""Complete-source reproduction contracts; local synthetic data only."""
import hashlib
import base64
import tempfile
import io
from pathlib import Path
import struct
import subprocess
import sys
import unittest
import warnings
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[4] / 'tool/research_evaluation'))
from document_source_reproduction import (
    ApprovedPdfTool, ReproductionError, reproduce, reproduce_all, validate_unique_bytes,
    INDIVIDUAL_BYTES, ARCHIVE_BYTES,
)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def archive(contents, duplicate=False):
    stream = io.BytesIO()
    with warnings.catch_warnings():
        warnings.simplefilter('ignore', UserWarning)
        with zipfile.ZipFile(stream, 'w', compression=zipfile.ZIP_DEFLATED) as z:
            z.writestr('content.xml', contents)
            if duplicate:
                z.writestr('content.xml', contents)
    return stream.getvalue()


def pdf(text=True):
    payload = b'BT /F1 12 Tf 72 720 Td (Complete source sample) Tj ET' if text else b'q 20 0 0 20 72 720 cm /Im1 Do Q'
    objects = [b'<< /Type /Catalog /Pages 2 0 R >>',
               b'<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
               b'<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
               b'<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
               b'<< /Length ' + str(len(payload)).encode() + b' >>\nstream\n' + payload + b'\nendstream']
    if not text:
        objects[2] = objects[2].replace(b'/Font << /F1 4 0 R >>', b'/XObject << /Im1 6 0 R >>')
        objects.append(b'<< /Type /XObject /Subtype /Image /Width 1 /Height 1 /ColorSpace /DeviceRGB /BitsPerComponent 8 /Length 3 >>\nstream\n\xff\x00\x00\nendstream')
    data = b'%PDF-1.4\n'; offsets = [0]
    for number, body in enumerate(objects, 1):
        offsets.append(len(data)); data += f'{number} 0 obj\n'.encode() + body + b'\nendobj\n'
    start = len(data)
    data += f'xref\n0 {len(objects) + 1}\n'.encode() + b'0000000000 65535 f \n'
    for offset in offsets[1:]:
        data += f'{offset:010} 00000 n \n'.encode()
    return data + f'trailer\n<< /Size {len(objects) + 1} /Root 1 0 R >>\nstartxref\n'.encode() + str(start).encode() + b'\n%%EOF\n'

# Genuine synthetic encrypted assets, created offline with installed gs/zip.
ENCRYPTED_PDF = base64.b64decode('JVBERi0xLjcKJcfsj6IKJSVJbnZvY2F0aW9uOiBwYXRoL2dzIC1xIC1kQkFUQ0ggLWROT1BBVVNFIC1zREVWSUNFPXBkZndyaXRlIC1zT3duZXJQYXNzd29yZD0/IC1zVXNlclBhc3N3b3JkPT8gLWRFbmNyeXB0aW9uUj0zIC1kS2V5TGVuZ3RoPTEyOCAtc091dHB1dEZpbGU9PyA/CjUgMCBvYmoKPDwvTGVuZ3RoIDYgMCBSL0ZpbHRlciAvRmxhdGVEZWNvZGU+PgpzdHJlYW0KISFfvQiodkiPJ+jkVQHkva5ensijHhSj4Z0ihvuvnJ75SThw6Tf28l70z1inG6CU/aHrahbGk0DnwLTVUCFr6k093SDZt/qzxkftEIXrSFQkI1RaaFS/g9qmZW5kc3RyZWFtCmVuZG9iago0IDAgb2JqCjw8L1R5cGUvUGFnZS9NZWRpYUJveCBbMCAwIDYxMiA3OTJdCi9Sb3RhdGUgMC9QYXJlbnQgMyAwIFIKL1Jlc291cmNlczw8L1Byb2NTZXRbL1BERiAvVGV4dF0KL0ZvbnQgOSAwIFIKPj4KL0NvbnRlbnRzIDUgMCBSCj4+CmVuZG9iagozIDAgb2JqCjw8IC9UeXBlIC9QYWdlcyAvS2lkcyBbCjQgMCBSCl0gL0NvdW50IDEKPj4KZW5kb2JqCjEgMCBvYmoKPDwvVHlwZSAvQ2F0YWxvZyAvUGFnZXMgMyAwIFIKL01ldGFkYXRhIDEwIDAgUgo+PgplbmRvYmoKMTAgMCBvYmoKPDwvVHlwZS9NZXRhZGF0YQovU3VidHlwZS9YTUwvTGVuZ3RoIDE0NTM+PnN0cmVhbQo8P3hwYWNrZXQgYmVnaW49J++7vycgaWQ9J1c1TTBNcENlaGlIenJlU3pOVGN6a2M5ZCc/Pgo8P2Fkb2JlLXhhcC1maWx0ZXJzIGVzYz0iQ1JMRiI/Pgo8eDp4bXBtZXRhIHhtbG5zOng9J2Fkb2JlOm5zOm1ldGEvJyB4OnhtcHRrPSdYTVAgdG9vbGtpdCAyLjkuMS0xMywgZnJhbWV3b3JrIDEuNic+CjxyZGY6UkRGIHhtbG5zOnJkZj0naHR0cDovL3d3dy53My5vcmcvMTk5OS8wMi8yMi1yZGYtc3ludGF4LW5zIycgeG1sbnM6aVg9J2h0dHA6Ly9ucy5hZG9iZS5jb20vaVgvMS4wLyc+CjxyZGY6RGVzY3JpcHRpb24gcmRmOmFib3V0PSIiIHhtbG5zOnBkZj0naHR0cDovL25zLmFkb2JlLmNvbS9wZGYvMS4zLycgcGRmOlByb2R1Y2VyPSdHUEwgR2hvc3RzY3JpcHQgMTAuMDYuMCcvPgo8cmRmOkRlc2NyaXB0aW9uIHJkZjphYm91dD0iIiB4bWxuczp4bXA9J2h0dHA6Ly9ucy5hZG9iZS5jb20veGFwLzEuMC8nPjx4bXA6TW9kaWZ5RGF0ZT4yMDI2LTEwLTAzVDA3OjQ3OjQ2KzAyOjAwPC94bXA6TW9kaWZ5RGF0ZT4KPHhtcDpDcmVhdGVEYXRlPjIwMjYtMTAtMDNUMDc6NDc6NDYrMDI6MDA8L3htcDpDcmVhdGVEYXRlPgo8eG1wOk1ldGFkYXRhRGF0ZT4yMDI2LTEwLTAzVDA3OjQ3OjQ2KzAyOjAwPC94bXA6TWV0YWRhdGFEYXRlPgo8eG1wOkNyZWF0b3JUb29sPlVua25vd25BcHBsaWNhdGlvbjwveG1wOkNyZWF0b3JUb29sPjwvcmRmOkRlc2NyaXB0aW9uPgo8cmRmOkRlc2NyaXB0aW9uIHJkZjphYm91dD0iIiB4bWxuczp4bXBNTT0naHR0cDovL25zLmFkb2JlLmNvbS94YXAvMS4wL21tLycgeG1wTU06RG9jdW1lbnRJRD0ndXVpZDo4MjVkNzYzMC1mNzBhLTExZmMtMDAwMC01OGEyY2U3N2Y5ZGEnLz4KPHJkZjpEZXNjcmlwdGlvbiByZGY6YWJvdXQ9IiIgeG1sbnM6eG1wTU09J2h0dHA6Ly9ucy5hZG9iZS5jb20veGFwLzEuMC9tbS8nIHhtcE1NOlJlbmRpdGlvbkNsYXNzPSdkZWZhdWx0Jy8+CjxyZGY6RGVzY3JpcHRpb24gcmRmOmFib3V0PSIiIHhtbG5zOnhtcE1NPSdodHRwOi8vbnMuYWRvYmUuY29tL3hhcC8xLjAvbW0vJyB4bXBNTTpWZXJzaW9uSUQ9JzEnLz4KPHJkZjpEZXNjcmlwdGlvbiByZGY6YWJvdXQ9IiIgeG1sbnM6ZGM9J2h0dHA6Ly9wdXJsLm9yZy9kYy9lbGVtZW50cy8xLjEvJyBkYzpmb3JtYXQ9J2FwcGxpY2F0aW9uL3BkZic+PGRjOnRpdGxlPjxyZGY6QWx0PjxyZGY6bGkgeG1sOmxhbmc9J3gtZGVmYXVsdCc+VW50aXRsZWQ8L3JkZjpsaT48L3JkZjpBbHQ+PC9kYzp0aXRsZT48L3JkZjpEZXNjcmlwdGlvbj4KPC9yZGY6UkRGPgo8L3g6eG1wbWV0YT4KICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgCiAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgIAo8P3hwYWNrZXQgZW5kPSd3Jz8+CmVuZHN0cmVhbQplbmRvYmoKOCAwIG9iago8PC9GaWx0ZXIvRmxhdGVEZWNvZGUKL1R5cGUvT2JqU3RtCi9OIDQKL0ZpcnN0IDE4L0xlbmd0aCAxNjk+PnN0cmVhbQoZsx85Mr+leRRBWt07cGbpW8lPy/zV7eGBQxVWm8rtTBQa8GestYdAfLBdZwSvpi6Q513o3qChAytBHa1hCqkKzxwdoFvPHEPLcvEs2/19XvZ47y9LpDFcmnEzSdS7LtpyiVHDG7g2mRLaXbgEQ32SLFjMlIVOeU6GckqH6nqAJoO2t8PqZcu/reQnKcPLQlpk8kAbjxihGDoHJ3/H1ugAcpf79kHFAeA7CmVuZHN0cmVhbQplbmRvYmoKMTEgMCBvYmoKPDwvRmlsdGVyIC9TdGFuZGFyZCAvViAyIC9MZW5ndGggMTI4IC9SIDMgL1AgLTQgL08gKM6czTtOropSkwSK2b+MYPpGC5H/kBHz+PbC32fXuck8KQovVSAonir0+gyfri+XsMPRv5Ur/Vwov05eTnWKQWQATlb/+gEIKT4+CmVuZG9iagoxMiAwIG9iago8PAovVHlwZSAvWFJlZgovU2l6ZSAxMwovUm9vdCAxIDAgUiAvSW5mbyAyIDAgUgovSUQgWzwxNkRBNThBQzBFNzE4MEJFOENFRkQxQUY4OERGOUFDQj48MTZEQTU4QUMwRTcxODBCRThDRUZEMUFGODhERjlBQ0I+XQovRW5jcnlwdCAxMSAwIFIgL0luZGV4IFswIDEzIF0KL1cgWzEgMiAyXQovRmlsdGVyIC9GbGF0ZURlY29kZS9MZW5ndGggNTYKPj4Kc3RyZWFtCnicJcnBDQAQEETRP+uyupI4iSY1pAHNsLi8/MwAe8scDCdJE6QSMP72MHn9JVmLN/fLggPdWQW7CmVuZHN0cmVhbQplbmRvYmoKc3RhcnR4cmVmCjI1MjIKJSVFT0YK')
ENCRYPTED_ZIP = base64.b64decode('UEsDBAoACQAAAPc9Q10RXudMEwAAAAcAAAALABwAY29udGVudC54bWxVVAkAAwKXwGoCl8BqdXgLAAEE6AMAAAToAwAAKC5sCioHJWZu06pDJmv2ywcmhVBLBwgRXudMEwAAAAcAAABQSwECHgMKAAkAAAD3PUNdEV7nTBMAAAAHAAAACwAYAAAAAAABAAAAtIEAAAAAY29udGVudC54bWxVVAUAAwKXwGp1eAsAAQToAwAABOgDAABQSwUGAAAAAAEAAQBRAAAAaAAAAAAA')


class ReproductionTests(unittest.TestCase):
    def run_recipe(self, recipe, parent, expected, **kwargs):
        return reproduce(recipe, parent, expected_parent_sha256=sha(parent),
                         expected_output_sha256=sha(expected), **kwargs)

    def test_complete_html_all_text_and_strict_encoding(self):
        body = b'<p>First &amp; last</p><script>hidden</script><div>Tail</div>'
        output, receipt = self.run_recipe('html_source_text_v1_strict_utf8', body, b'First & last\nTail\n')
        self.assertEqual(output, b'First & last\nTail\n')
        self.assertEqual(receipt['evidence_scope'], 'complete_byte_preprocessing_only')
        with self.assertRaisesRegex(ReproductionError, 'representation_invalid'):
            self.run_recipe('html_source_text_v1_strict_utf8', b'<p>\xff</p>', b'')

    def test_unknown_recipe_and_changed_parent(self):
        with self.assertRaisesRegex(ReproductionError, 'unknown_recipe'):
            self.run_recipe('task_supplied_command', b'a', b'a')
        with self.assertRaisesRegex(ReproductionError, 'parent_identity_changed'):
            reproduce('pdf_text_splitlines_lf', b'changed', expected_parent_sha256=sha(b'original'), expected_output_sha256=sha(b'changed\n'))

    def test_partial_companion_rejected(self):
        with self.assertRaisesRegex(ReproductionError, 'complete_output_identity_mismatch'):
            self.run_recipe('html_source_text_v1_strict_utf8', b'<p>First</p><p>Last</p>', b'First\n')

    def test_complete_xml_chain_preserves_values_attributes_and_repetitions(self):
        xml = b'<?xml version="1.0"?>\r\n<root repeat="1000"><cell formula="A1+2">3</cell><tail>all</tail></root>'
        extracted, _ = self.run_recipe('ods_unique_content_xml', archive(xml), xml)
        lines = xml.replace(b'><', b'>\n<')
        actual, _ = self.run_recipe('xml_adjacent_element_lf', extracted, lines)
        final, _ = self.run_recipe('xml_crlf_to_lf', actual, lines.replace(b'\r\n', b'\n'))
        self.assertIn(b'repeat="1000"', final)
        self.assertIn(b'formula="A1+2"', final)
        self.assertIn(b'<tail>all</tail>', final)

    def test_duplicate_zip_rejected_even_equal_bytes(self):
        with self.assertRaisesRegex(ReproductionError, 'archive_content_xml_not_unique'):
            self.run_recipe('ods_unique_content_xml', archive(b'<root/>', True), b'<root/>')

    def test_genuine_encrypted_zip_rejected(self):
        with zipfile.ZipFile(io.BytesIO(ENCRYPTED_ZIP)) as z:
            self.assertEqual(z.read('content.xml', pwd=b'synthetic-fixture'), b'<root/>')
        with self.assertRaisesRegex(ReproductionError, 'archive_encrypted'):
            self.run_recipe('ods_unique_content_xml', ENCRYPTED_ZIP, b'<root/>')

    def test_encrypted_zip_rejected(self):
        raw = bytearray(archive(b'<root/>'))
        for signature, offset in [(b'PK\x03\x04', 6), (b'PK\x01\x02', 8)]:
            index = raw.index(signature) + offset
            struct.pack_into('<H', raw, index, struct.unpack_from('<H', raw, index)[0] | 1)
        with self.assertRaisesRegex(ReproductionError, 'archive_encrypted'):
            self.run_recipe('ods_unique_content_xml', bytes(raw), b'<root/>')

    def test_archive_expansion_and_member_limit(self):
        with self.assertRaisesRegex(ReproductionError, 'archive_expansion_limit'):
            self.run_recipe('ods_unique_content_xml', archive(b'x' * (ARCHIVE_BYTES + 1)), b'')
        with self.assertRaisesRegex(ReproductionError, 'individual_source_limit'):
            self.run_recipe('ods_unique_content_xml', archive(b'x' * (INDIVIDUAL_BYTES + 1)), b'')

    def test_understated_central_size_and_forged_prefix_crc_refused(self):
        raw = bytearray(archive(b'<root/>' + b'x' * (INDIVIDUAL_BYTES + 1)))
        central = raw.index(b'PK\x01\x02')
        struct.pack_into('<I', raw, central + 24, 7)
        # ZipFile otherwise truncates to advertised size; a forged CRC can
        # make that prefix look like a complete XML companion.
        import zlib
        struct.pack_into('<I', raw, central + 16, zlib.crc32(b'<root/>'))
        with zipfile.ZipFile(io.BytesIO(raw)) as z:
            self.assertEqual(z.read('content.xml'), b'<root/>')
        with self.assertRaisesRegex(ReproductionError, 'individual_source_limit'):
            self.run_recipe('ods_unique_content_xml', bytes(raw), b'<root/>')

    def test_unsupported_compression_typed_refusal(self):
        raw = bytearray(archive(b'<root/>'))
        struct.pack_into('<H', raw, raw.index(b'PK\x01\x02') + 10, 99)
        struct.pack_into('<H', raw, 8, 99)
        with self.assertRaisesRegex(ReproductionError, 'archive_unsupported_compression'):
            self.run_recipe('ods_unique_content_xml', bytes(raw), b'<root/>')

    def test_corrupt_zip_and_xml_rejected(self):
        for body in [b'not zip', archive(b'<unclosed>')]:
            with self.assertRaisesRegex(ReproductionError, 'archive_invalid'):
                self.run_recipe('ods_unique_content_xml', body, b'')

    def test_unique_aggregate_counts_duplicates_once_and_rejects_overflow(self):
        data = b'a' * INDIVIDUAL_BYTES
        self.assertEqual(validate_unique_bytes([data] * 20), INDIVIDUAL_BYTES)
        with self.assertRaisesRegex(ReproductionError, 'unique_source_limit'):
            validate_unique_bytes([bytes([n]) * INDIVIDUAL_BYTES for n in range(5)])
        with self.assertRaisesRegex(ReproductionError, 'individual_source_limit'):
            validate_unique_bytes([data + b'x'])

    def test_pdf_lf_normalization_all_lines(self):
        actual, _ = self.run_recipe('pdf_text_splitlines_lf', b'first\r\nsecond\fthird\n', b'first\nsecond\nthird\n')
        self.assertEqual(actual, b'first\nsecond\nthird\n')

    def test_batch_atomic_complete_outputs_and_unknown_fields(self):
        request = {'recipe': 'pdf_text_splitlines_lf', 'parent': b'full\fsource',
                   'expected_parent_sha256': sha(b'full\fsource'),
                   'expected_output_sha256': sha(b'full\nsource\n')}
        self.assertEqual(len(reproduce_all([request, request])), 2)
        bad = dict(request, command='arbitrary')
        with self.assertRaisesRegex(ReproductionError, 'invalid_reproduction_request'):
            reproduce_all([bad])
        partial = dict(request, expected_output_sha256=sha(b'full\n'))
        with self.assertRaisesRegex(ReproductionError, 'complete_output_identity_mismatch'):
            reproduce_all([request, partial])

    def test_batch_aggregate_before_any_transform(self):
        requests = [{'recipe': 'unknown', 'parent': bytes([n]) * INDIVIDUAL_BYTES,
                     'expected_parent_sha256': 'irrelevant', 'expected_output_sha256': 'irrelevant'}
                    for n in range(5)]
        with self.assertRaisesRegex(ReproductionError, 'unique_source_limit'):
            reproduce_all(requests)

    def test_pdf_authority_required(self):
        with self.assertRaisesRegex(ReproductionError, 'pdf_operator_authority_required'):
            self.run_recipe('pdf_poppler_layout_full_utf8', pdf(), b'')


class ActualPinnedPdfTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        path = Path('/usr/bin/pdftotext')
        if not path.is_file():
            raise unittest.SkipTest('local operator-reviewed Poppler unavailable')
        version = subprocess.run([str(path), '-v'], capture_output=True, check=True).stderr.decode().strip()
        cls.tool = ApprovedPdfTool(path, sha(path.read_bytes()), version, 'synthetic-focused-test-local-Poppler-review')

    def execute(self, data, expected=b''):
        return reproduce('pdf_poppler_layout_full_utf8', data,
                         expected_parent_sha256=sha(data), expected_output_sha256=sha(expected), pdf_tool=self.tool)

    def test_actual_pdf_complete_text(self):
        result, receipt = self.execute(pdf(), b'Complete source sample\n\x0c')
        self.assertEqual(result, b'Complete source sample\n\x0c')
        self.assertEqual(receipt['pdf_tool_sha256'], self.tool.executable_sha256)

    def test_corrupt_pdf(self):
        with self.assertRaisesRegex(ReproductionError, 'pdf_extraction_failed'):
            self.execute(b'%PDF-1.4\ncorrupt')

    def test_blank_image_only_page(self):
        with self.assertRaisesRegex(ReproductionError, 'pdf_empty_text_layer'):
            self.execute(pdf(False))

    def test_genuine_password_protected_pdf_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            p = Path(directory) / 'encrypted.pdf'
            p.write_bytes(ENCRYPTED_PDF)
            result = subprocess.run([str(self.tool.executable), '-upw', 'synthetic-user', str(p), '-'], capture_output=True, check=True)
            self.assertIn(b'Complete source sample', result.stdout)
        with self.assertRaisesRegex(ReproductionError, 'pdf_encrypted_or_ambiguous'):
            self.execute(ENCRYPTED_PDF)

    def test_encrypted_dictionary_refused(self):
        with self.assertRaisesRegex(ReproductionError, 'pdf_encrypted_or_ambiguous'):
            self.execute(pdf() + b'\n/Encrypt 6 0 R')

    def test_changed_tool_pin(self):
        tool = ApprovedPdfTool(self.tool.executable, '0' * 64, self.tool.version_response, 'review')
        with self.assertRaisesRegex(ReproductionError, 'pdf_tool_identity_changed'):
            reproduce('pdf_poppler_layout_full_utf8', pdf(), expected_parent_sha256=sha(pdf()), expected_output_sha256=sha(b''), pdf_tool=tool)

    def test_pdf_tool_changed_during_actual_extraction_refused(self):
        with tempfile.TemporaryDirectory() as directory:
            executable = Path(directory) / 'reviewed-pdf-tool'
            program = ('#!' + sys.executable + '\nimport pathlib,subprocess,sys\n'
                       'status=subprocess.run([' + repr(str(self.tool.executable)) + '] + sys.argv[1:]).returncode\n'
                       'if sys.argv[1:] != ["-v"]:\n'
                       ' p=pathlib.Path(__file__);p.write_bytes(p.read_bytes()+b"\\n#changed\\n")\n'
                       'sys.exit(status)\n')
            executable.write_text(program)
            executable.chmod(0o700)
            approved = ApprovedPdfTool(executable, sha(executable.read_bytes()),
                                       self.tool.version_response, 'synthetic-reviewed-proxy')
            with self.assertRaisesRegex(ReproductionError, 'pdf_tool_identity_changed'):
                reproduce('pdf_poppler_layout_full_utf8', pdf(),
                          expected_parent_sha256=sha(pdf()),
                          expected_output_sha256=sha(b'Complete source sample\n\x0c'), pdf_tool=approved)

    def test_changed_tool_version(self):
        tool = ApprovedPdfTool(self.tool.executable, self.tool.executable_sha256, 'wrong', 'review')
        with self.assertRaisesRegex(ReproductionError, 'pdf_tool_version_changed'):
            reproduce('pdf_poppler_layout_full_utf8', pdf(), expected_parent_sha256=sha(pdf()), expected_output_sha256=sha(b''), pdf_tool=tool)


if __name__ == '__main__':
    unittest.main()
