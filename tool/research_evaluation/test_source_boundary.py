# SPDX-License-Identifier: MIT
import hashlib
import json
import unittest

from source_boundary import FINITE_BOUNDARY, refusal, validate_task


class SourceBoundaryTest(unittest.TestCase):
    def test_default_retains_original_dispatch(self):
        self.assertIsNone(refusal(None, {}, 'web_extract', {'urls': ['https://unknown.example']}))

    def test_explicit_unknown_fence_is_before_dispatch_and_hashes_urls(self):
        url = 'https://unknown.example/private?query=one'
        denied = refusal(FINITE_BOUNDARY, {}, 'web_extract', {'urls': [url]})
        self.assertEqual(json.loads(denied['result'])['status'], 'denied')
        self.assertFalse(denied['receipt']['original_dispatcher_called'])
        self.assertFalse(denied['receipt']['network_attempted'])
        self.assertEqual(denied['receipt']['unknown_url_sha256'], [hashlib.sha256(url.encode()).hexdigest()])
        self.assertNotIn(url, json.dumps(denied['receipt']))

    def test_known_urls_retain_actual_dispatch_even_json_arguments(self):
        sources = {'https://known.example/a': {}}
        self.assertIsNone(refusal(FINITE_BOUNDARY, sources, 'web_extract', json.dumps({'urls': list(sources)})))

    def test_mixed_batch_does_not_claim_partial_original_dispatch(self):
        denied = refusal(FINITE_BOUNDARY, {'https://known.example': {}}, 'web_extract', {'urls': ['https://known.example', 'https://unknown.example']})
        self.assertEqual(denied['receipt']['unknown_url_count'], 1)
        self.assertFalse(denied['receipt']['original_dispatcher_called'])

    def test_unrelated_and_malformed_calls_retain_original_validation(self):
        for name, args in [('terminal', {}), ('web_extract', '{'), ('web_extract', {'urls': [1]}), ('web_extract', {'url': 'https://unknown.example'})]:
            self.assertIsNone(refusal(FINITE_BOUNDARY, {}, name, args))

    def test_invalid_declarations_fail_closed(self):
        valid = dict(source_boundary=FINITE_BOUNDARY, autonomy='ask_every_time', permission_controls=[], source_routes=[])
        validate_task(valid)
        for boundary in [True, '', {}, 'allow_all']:
            with self.assertRaises(ValueError):
                validate_task(dict(valid, source_boundary=boundary))
        with self.assertRaises(ValueError):
            validate_task(dict(valid, autonomy='fully_autonomous'))
        with self.assertRaises(ValueError):
            refusal('allow_all', {}, 'web_extract', {'urls': []})


if __name__ == '__main__':
    unittest.main()
