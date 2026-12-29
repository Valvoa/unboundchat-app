# SPDX-License-Identifier: MIT
import json
from pathlib import Path
import tempfile
import unittest

from diagnostics import child_tail, safe_line, dart_early_exit


class SanitizedDiagnostics(unittest.TestCase):
    def test_arbitrary_values_urls_codes_and_multiline_credentials_are_redacted(self):
        secret = 'lower_case_fake_secret_code'
        lines = [f'api_key={secret}', f'Bearer {secret}', f'{{"code":"{secret}"}}',
                 f'https://127.0.0.1/path?code={secret}', '-----BEGIN PRIVATE KEY-----',
                 secret, '-----END PRIVATE KEY-----', f'error: TypeError {secret}']
        output = '\n'.join(map(safe_line, lines))
        self.assertNotIn(secret, output)
        self.assertNotIn('https:', output)
        self.assertNotIn('PRIVATE KEY', output)
        self.assertIn('TypeError', output)
        self.assertIn('[REDACTED]', output)

    def test_bun_and_wrangler_bind_messages_become_the_same_fixed_code(self):
        for line in ['error: Failed to start server. Is port 20000 in use?',
                     'code: "EADDRINUSE"', 'listen EADDRINUSE: address already in use 127.0.0.1:20000']:
            self.assertIn('address_in_use', json.loads(safe_line(line))['codes'])

    def test_only_last_twenty_lines_survive_and_non_utf8_is_safe(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            path = Path(tmp) / 'child.log'
            path.write_bytes(b'error: manual_cli_failed\n' * 21 + b'\xffapi_key=private\n')
            tail = child_tail(path)
            self.assertEqual(len(tail), 20)
            self.assertEqual(tail[-1], '[REDACTED]')
            self.assertNotIn('private', str(tail))

    def test_no_log_is_an_explicit_fixed_diagnostic(self):
        self.assertEqual(child_tail(Path(__file__).with_name('absent-child.log')), ['child_log_missing'])


class DartEarlyExit(unittest.TestCase):
    # Built from parts: a literal marker here would end the one fake PEM span
    # that .gitleaks.toml allows in this file.
    dashes = '-' * 5
    unknown_startup = '\n'.join([
        'could not open /privatehome/runner/socket',
        'C:\\privatehome\\runner missing',
        'fetching https://privatehost/path?code=querysentinel failed',
        'Authorization: Bearer bearersentinel',
        f'{dashes}BEGIN PRIVATE KEY{dashes}', 'pemsentinel',
        f'{dashes}END PRIVATE KEY{dashes}',
        'cache id abc123abc123abc123abc123 rejected',
        'mode=assignmentsentinel',
        'flutter tool could not start the engine',
    ]) + '\n'

    def summarize(self, stderr='', stdout='', **options):
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            output, errors = Path(tmp) / 'dart.log', Path(tmp) / 'dart.stderr.log'
            output.write_text(stdout)
            errors.write_text(stderr)
            return dart_early_exit(output, errors, 1, 40123, **options)

    def test_unknown_startup_stderr_keeps_bounded_masked_excerpts(self):
        summary = self.summarize(self.unknown_startup, 'stdoutsentinel\n')
        self.assertEqual(summary['stage'], 'tool_startup')
        self.assertEqual(summary['exitCode'], 1)
        self.assertEqual(summary['elapsedMs'], 40123)
        self.assertEqual(summary['firstErrorType'], 'unclassified_error')
        self.assertEqual(summary['codes'], [])
        self.assertEqual(summary['stderrTail'], ['[REDACTED]'] * 10)
        self.assertEqual(summary['unclassifiedStderr'], [
            'could not open [PATH]', 'fetching [URL]', 'cache id [REDACTED] rejected',
            'flutter tool could not start the engine'])
        encoded = json.dumps(summary)
        for forbidden in ['privatehome', 'privatehost', 'querysentinel', 'bearersentinel',
                          'pemsentinel', 'PRIVATE KEY', 'abc123abc123abc123abc123',
                          'assignmentsentinel', 'stdoutsentinel']:
            self.assertNotIn(forbidden, encoded)

    def test_startup_excerpts_are_capped_before_and_after_masking(self):
        summary = self.summarize(
            'oversized diagnostic ' * 5000 + '\n' + 'engine 1 ' * 40 + '\n'
            + 'ordinary diagnostic\n' * 4)
        excerpts = summary['unclassifiedStderr']
        self.assertEqual(len(excerpts), 5)
        self.assertTrue(excerpts[0].startswith('oversized diagnostic'))
        self.assertTrue(excerpts[1].startswith('engine [REDACTED] engine'))
        self.assertEqual(excerpts[2:], ['ordinary diagnostic'] * 3)
        self.assertTrue(all(len(line) <= 160 for line in excerpts))
        # The cut must not turn a key-like token into a plain-looking word.
        cut = self.summarize('word ' * 31 + 'abcde0123456789\n')['unclassifiedStderr']
        self.assertEqual(cut, [' '.join(['word'] * 31)])

    def test_unknown_stderr_is_excerpted_only_at_tool_startup(self):
        for stage, stdout, options in [
            ('readiness', '', {'test_started': True}),
            ('runtime', '', {'runtime_ready': True}),
            ('compile', 'Compilation failed\n', {}),
        ]:
            with self.subTest(stage=stage):
                summary = self.summarize(self.unknown_startup, stdout, **options)
                self.assertEqual(summary['stage'], stage)
                self.assertEqual(summary['unclassifiedStderr'], [])

    def test_fixture_for_each_stage(self):
        fixtures = [
            ('compile', '/private/lib/example.dart:12:3: Error: private detail', '', {}, 'Error'),
            ('tool_startup', 'ProcessException: Cannot run program /private/tool', '', {}, 'ProcessException'),
            ('readiness', 'SocketException: Connection refused: private-url',
             '00:03 +0: production hosted stack\n', {}, 'SocketException'),
            ('runtime', 'StateError: private operation', '', {'runtime_ready': True}, 'StateError'),
        ]
        for stage, stderr, stdout, options, error_type in fixtures:
            with self.subTest(stage=stage):
                summary = self.summarize(stderr, stdout, **options)
                self.assertEqual(summary['stage'], stage)
                self.assertEqual(summary['firstErrorType'], error_type)
                self.assertEqual(summary['exitCode'], 1)
                self.assertEqual(summary['elapsedMs'], 40123)
                self.assertNotIn('private', json.dumps(summary))

    def test_first_type_and_compile_cause_survive_a_long_stack(self):
        summary = self.summarize(
            '/private/a.dart:1:2: Error: secret\n' + 'secret frame\n' * 10000 + 'StateError: secret\n')
        self.assertEqual(summary['stage'], 'compile')
        self.assertEqual(summary['firstErrorType'], 'Error')
        self.assertIn('compilation_failed', summary['codes'])
        self.assertEqual(len(summary['stderrTail']), 20)
        self.assertNotIn('secret', json.dumps(summary))

    def test_oversized_stderr_line_counts_as_one_tail_line(self):
        summary = self.summarize('TypeError: ' + 'private' * 30000 + '\nError: private\n')
        self.assertEqual(len(summary['stderrTail']), 2)
        self.assertEqual(summary['firstErrorType'], 'TypeError')
        self.assertNotIn('private', json.dumps(summary))

    def test_stderr_tail_does_not_contain_stdout_and_types_follow_source_order(self):
        summary = self.summarize('StateError: Error secret\n', 'TypeError: other-secret\n')
        self.assertEqual(summary['firstErrorType'], 'StateError')
        self.assertNotIn('TypeError', str(summary['stderrTail']))
        self.assertNotIn('secret', json.dumps(summary))

    def test_stdout_compile_failure_is_retained_when_stderr_is_empty(self):
        summary = self.summarize(stdout='/private/a.dart:1:2: Error: private-content\nCompilation failed\n')
        self.assertEqual(summary['stage'], 'compile')
        self.assertEqual(summary['firstErrorType'], 'Error')
        self.assertEqual(summary['stderrTail'], [])

    def test_cache_and_path_fixtures_produce_fixed_codes(self):
        for message, stage, code in [
            ("Error: Couldn't resolve the package 'private_package'", 'compile', 'pub_cache_missing'),
            ('Invalid kernel binary: private snapshot', 'tool_startup', 'flutter_cache_invalid'),
            ('private-tool: command not found', 'tool_startup', 'tool_not_found'),
        ]:
            with self.subTest(code=code):
                summary = self.summarize(message)
                self.assertEqual(summary['stage'], stage)
                self.assertIn(code, summary['codes'])
                self.assertNotIn('private', json.dumps(summary))

    def test_readiness_marker_and_unknown_type_are_explicit(self):
        summary = self.summarize('private detail', test_started=True)
        self.assertEqual(summary['stage'], 'readiness')
        self.assertEqual(summary['firstErrorType'], 'unclassified_error')
        self.assertEqual(summary['stderrTail'], ['[REDACTED]'])
        self.assertEqual(self.summarize()['stage'], 'tool_startup')

    def test_loading_without_a_started_test_identifies_compile_stage(self):
        loading = '00:00 +0: loading /private/hosted_test.dart\n'
        summary = self.summarize('Error: private detail', loading)
        self.assertEqual(summary['stage'], 'compile')
        self.assertEqual(summary['firstErrorType'], 'Error')
        self.assertNotIn('private', json.dumps(summary))
        self.assertEqual(self.summarize(stdout=loading + '00:03 +0: production hosted stack\n')['stage'],
                         'readiness')

    def test_missing_logs_and_invalid_utf8_are_safe(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as tmp:
            missing = Path(tmp) / 'missing'
            errors = Path(tmp) / 'errors'
            errors.write_bytes(b'\xffTypeError: private\n')
            summary = dart_early_exit(missing, errors, 1, 100)
            self.assertEqual(summary['firstErrorType'], 'TypeError')
            self.assertIn('child_log_missing', summary['codes'])
            self.assertNotIn('private', json.dumps(summary))

    def test_capabilities_paths_unknown_types_and_codes_cannot_escape(self):
        summary = self.summarize('\n'.join([
            'Bearer private-secret', 'https://private/path?code=private-secret',
            '/private/file.dart:2:3: Error: private-content',
            '{"code":"private_secret", "type":"PrivateError"}',
            '-----BEGIN PRIVATE KEY-----', 'private-secret', '-----END PRIVATE KEY-----',
        ]))
        encoded = json.dumps(summary)
        for forbidden in ['private', 'PrivateError', 'https:', 'PRIVATE KEY', '/file.dart']:
            self.assertNotIn(forbidden, encoded)
