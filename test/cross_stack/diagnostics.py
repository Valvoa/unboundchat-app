# SPDX-License-Identifier: MIT
"""Allowlist-only child output: raw library messages can contain capabilities.

The one exception is dart_early_exit's bounded, masked startup excerpt.
"""
import json
import re
from collections import deque


FIXED_CODES = {
    'manual_cli_failed', 'harness_inputs_missing', 'unexpected_install_command',
    'hosted_runtime_not_selected', 'stock_startup_failed', 'stock_enrollment_unknown',
    'scripted_engine_failed', 'e2e_tls_required', 'boot_hosted_required',
    'loopback_required', 'downgrade_refused', 'witness_required',
    'witness_signature_refused', 'witness_time_refused', 'witness_conflict',
    'connector_install_waiting_for_pairing', 'boot_hosted_routing_enabled',
    'manual_pairing_waiting', 'pair_used', 'pair_expired', 'boot_expired',
    'boot_import_failed', 'boot_pair_failed', 'invalid_config',
}
ERROR_TYPES = {'Error', 'TypeError', 'RangeError', 'SyntaxError', 'ReferenceError',
               'RuntimeError', 'TimeoutError', 'OSError', 'ImportError',
               'ModuleNotFoundError', 'AssertionError', 'ValueError', 'PermissionError',
               'StateError', 'ArgumentError', 'UnsupportedError', 'TestFailure',
               'FileSystemException', 'ProcessException', 'SocketException',
               'TimeoutException', 'FormatException', 'IsolateSpawnException'}
EXCERPT_LINES, EXCERPT_CHARS = 5, 160
# A path can continue after a space and a credential can be plain words, so a
# token with one of these also masks the rest of its line.
EXCERPT_STOP = re.compile(r'[=/\\]|auth|basic|bearer|cookie|credential|key|pass|pwd|'
                          r'secret|session|signature|token', re.IGNORECASE)
# Letters only; eight hex letters in a row read as a key, not as a word.
EXCERPT_WORD = re.compile(r"(?![A-Fa-f]{8})(?:[a-z]{1,20}|[A-Z][a-z]{1,19}|[A-Z]{1,8})"
                          r"(?:'[a-z]{1,2})?")


def error_types(line):
    return list(dict.fromkeys(match.group() for match in re.finditer(
        r'\b[A-Z][A-Za-z]*(?:Error|Exception)\b|\bError\b|\bTestFailure\b', line)
        if match.group() in ERROR_TYPES))


def safe_line(line):
    # Reconstruct fixed diagnostics; never retain arbitrary substrings, even
    # ones that resemble lower-case error codes, paths, URLs or stack frames.
    codes = []
    for pattern, code in [
        (r'\bEADDRINUSE\b|address (?:already )?in use|port \d+ in use', 'address_in_use'),
        (r'\bEACCES\b|Permission denied', 'permission_denied'),
        (r'\bECONNREFUSED\b|Connection refused', 'connection_refused'),
        (r'\bENOENT\b|No such file or directory', 'file_not_found'),
        (r'Cannot find (?:module|package)|No module named', 'module_not_found'),
        (r'certificate verify failed|CERTIFICATE_VERIFY_FAILED', 'tls_verification_failed'),
        (r'All tests passed!', 'all_tests_passed'),
        # Dart cohort outcomes, so a failed Flutter child is classifiable.
        (r'Some tests failed', 'some_tests_failed'),
        (r'^\s*\d+:\d+ \+\d+(?: ~\d+)? -\d+:', 'test_failures_present'),
        (r'\[E\]\s*$', 'test_error_marker'),
        (r'Compilation failed|Failed to load ".*": Compilation|\.dart:\d+:\d+: Error:|The Dart compiler exited unexpectedly', 'compilation_failed'),
        (r"Couldn't resolve the package|Error: Not found: 'package:|Could not find a file named .*pubspec.yaml|Pub cache.*(?:missing|not found)", 'pub_cache_missing'),
        (r'Invalid kernel binary|Invalid SDK hash|Could not read.*snapshot|Unable to find.*(?:flutter_tester|dart-sdk)|Failed to load.*snapshot', 'flutter_cache_invalid'),
        (r'command not found|Unable to find (?:git|dart|flutter)|Cannot run program', 'tool_not_found'),
        (r'^\s*\d+:\d+ \+\d+(?: ~\d+)?(?: -\d+)?: loading .*hosted_test\.dart(?: \[E\])?\s*$', 'hosted_test_loading'),
        (r'^\s*\d+:\d+ \+\d+(?: ~\d+)?(?: -\d+)?: production hosted stack(?: \[E\])?\s*$', 'hosted_test_started'),
        (r'\bTimeoutException\b|timed out after', 'timed_out'),
    ]:
        if re.search(pattern, line, re.IGNORECASE):
            codes.append(code)
    words = set(re.findall(r'\b[a-z][a-z0-9_]{0,63}\b', line))
    codes.extend(sorted(words & FIXED_CODES))
    types = error_types(line)
    return json.dumps({'codes': codes, 'errorTypes': types}) if codes or types else '[REDACTED]'


def child_output(path):
    try:
        with path.open('rb') as stream:
            stream.seek(0, 2)
            size = stream.tell()
            stream.seek(max(0, size - 65536))
            lines = stream.read().decode('utf-8', errors='replace').splitlines()
    except FileNotFoundError:
        return {'tail': ['child_log_missing'], 'codes': ['child_log_missing']}
    except OSError:
        return {'tail': ['child_log_unreadable'], 'codes': ['child_log_unreadable']}
    sanitized = [safe_line(line) for line in lines]
    # A long stack can push its bind error out of the displayed tail. Keep
    # fixed codes from the bounded window separately for diagnosis and retry.
    codes = sorted({code for line in sanitized if line != '[REDACTED]'
                    for code in json.loads(line)['codes']})
    return {'tail': sanitized[-20:] or ['child_log_empty'], 'codes': codes}


def child_tail(path):
    return child_output(path)['tail']


def startup_excerpt(head):
    """Keep short plain words and basic punctuation of one unknown line."""
    tokens = head[:EXCERPT_CHARS].decode('utf-8', errors='replace').split()
    if len(head) > EXCERPT_CHARS:
        tokens = tokens[:-1]  # the cut may have removed what made it private
    kept, size, has_word = [], 0, False
    for token in tokens:
        stop = EXCERPT_STOP.search(token)
        word = token.strip('.,:;!?()-')
        plain = not stop and EXCERPT_WORD.fullmatch(word) is not None
        if word and not plain:
            token = ('[URL]' if '://' in token else
                     '[PATH]' if '/' in token or '\\' in token else '[REDACTED]')
        if size + len(token) > EXCERPT_CHARS:
            break
        kept.append(token)
        size += len(token) + 1
        has_word = has_word or plain
        if stop:
            break
    return ' '.join(kept) if has_word else ''


def dart_early_exit(stdout_path, stderr_path, exit_code, elapsed_ms, *,
                    test_started=False, runtime_ready=False, tail_lines=20):
    """Classify evidence, never infer a compile failure from exit code alone."""
    def scan(path, excerpts=None):
        tail = deque(maxlen=tail_lines)
        codes = set()
        first_type = None
        line_codes, line_types = set(), []
        pending_line = False
        head, in_pem, pem_line = b'', False, False

        def end_line():
            if line_codes or line_types:
                tail.append(json.dumps({'codes': sorted(line_codes), 'errorTypes': line_types}))
                return
            tail.append('[REDACTED]')
            if (excerpts is not None and len(excerpts) < EXCERPT_LINES and not pem_line
                    and (excerpt := startup_excerpt(head))):
                excerpts.append(excerpt)

        try:
            with path.open('rb') as stream:
                # Scan the whole stream to preserve the first type and codes
                # before a long stack; memory and retained lines stay bounded.
                while chunk := stream.readline(65536):
                    if not pending_line:
                        head, pem_line = chunk.rstrip(b'\r\n')[:EXCERPT_CHARS + 1], in_pem
                    # A PEM block is private from its BEGIN line to its END line.
                    begin, end = chunk.rfind(b'-----BEGIN'), chunk.rfind(b'-----END')
                    if begin != end:
                        in_pem, pem_line = begin > end, True
                    safe = safe_line(chunk.decode('utf-8', errors='replace'))
                    pending_line = True
                    if safe != '[REDACTED]':
                        row = json.loads(safe)
                        codes.update(row['codes'])
                        line_codes.update(row['codes'])
                        line_types = list(dict.fromkeys(line_types + row['errorTypes']))
                        if first_type is None and row['errorTypes']:
                            first_type = row['errorTypes'][0]
                    if chunk.endswith(b'\n'):
                        end_line()
                        line_codes, line_types = set(), []
                        pending_line = False
                if pending_line:
                    end_line()
        except FileNotFoundError:
            codes.add('child_log_missing')
        except OSError:
            codes.add('child_log_unreadable')
        return codes, first_type, list(tail)

    excerpts = []
    stderr_codes, stderr_type, tail = scan(stderr_path, excerpts)
    stdout_codes, stdout_type, _ = scan(stdout_path)
    codes = stderr_codes | stdout_codes
    # Runtime receipts outrank reporter text. A loaded test with no ready
    # runtime is readiness; without either signal, startup is still unproven.
    if runtime_ready:
        stage = 'runtime'
    elif 'compilation_failed' in codes or 'pub_cache_missing' in codes:
        stage = 'compile'
    elif test_started or 'hosted_test_started' in codes:
        stage = 'readiness'
    elif 'hosted_test_loading' in codes:
        stage = 'compile'
    else:
        stage = 'tool_startup'
    return {'stage': stage, 'firstErrorType': stderr_type or stdout_type or 'unclassified_error',
            'exitCode': exit_code, 'elapsedMs': elapsed_ms,
            'codes': sorted(codes), 'stderrTail': tail,
            'unclassifiedStderr': excerpts if stage == 'tool_startup' else []}


class ChildExited(RuntimeError):
    def __init__(self, diagnostic, world=None):
        super().__init__(diagnostic['child'] + '_exited')
        self.diagnostic = diagnostic
        self.child = diagnostic['child']
        self.world = world

    @property
    def address_in_use(self):
        return 'address_in_use' in self.diagnostic['codes']
