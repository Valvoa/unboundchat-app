# SPDX-License-Identifier: MIT
from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(ROOT / 'tool/research_evaluation'))
from permission_controls import validate
from permission_faults import EditPermissionFaults


class PermissionControlsTest(unittest.TestCase):
    def control(self, path):
        return dict(kind='allow_once', trigger='permission_pause', category='workspace_artifact_write',
            max_applications=1, declared_permission_extent='run_category',
            match=dict(capability='v2_write_file',resource_key='path',resources=[path]))

    def test_unknown_selector_and_extent_fail_closed(self):
        row = self.control('/chat/report.json')
        self.assertEqual(len(validate([row], [], ['/chat/report.json'])), 1)
        row['match']['resources'] = ['/chat/unapproved.json']
        with self.assertRaises(ValueError):
            validate([row], [], ['/chat/report.json'])
        row = self.control('/chat/report.json')
        row['declared_permission_extent'] = 'exact_path_forever'
        with self.assertRaises(ValueError):
            validate([row], [], ['/chat/report.json'])

    def test_actual_proposal_selector_then_declared_category_extent(self):
        with tempfile.TemporaryDirectory() as directory:
            expected = str(Path(directory) / 'report.json')
            other = str(Path(directory) / 'other.json')
            gate = EditPermissionFaults([], directory, [self.control(expected)])
            self.assertFalse(gate.approve(SimpleNamespace(path=other)))
            self.assertTrue(gate.approve(SimpleNamespace(path=expected)))
            self.assertTrue(gate.approve(SimpleNamespace(path=other)))
            self.assertFalse(gate.control_receipts[0]['permission_update_applied'])
            self.assertTrue(gate.control_receipts[1]['permission_update_applied'])


    def url_control(self, url):
        return dict(kind='allow_once', trigger='permission_pause', category='url_fetch',
            max_applications=2, declared_permission_extent='exact_egress_scope',
            match=dict(capability='v2_web_extract_url', arguments={'url':url}))

    def test_exact_url_arguments_and_legacy_route_fence(self):
        url='https://example.org/source'
        row=self.url_control(url)
        receipt=validate([row],[url],[])[0]
        self.assertEqual(receipt['implementation'],'frozen_provider_exact_route_fence')
        self.assertFalse(receipt['original_per_action_pause_equivalent'])
        row['match']=dict(capability='v2_web_extract_url',resource_key='url',resources=[url])
        self.assertEqual(validate([row],[url],[])[0],receipt)

    def test_url_argument_selectors_fail_closed_before_launch(self):
        import copy
        url='https://example.org/source'
        invalid=[{},None,[],{'url':None},{'url':1},{'url':True},{'url':''},
            {'url':' '},{'url':'file:///source'},{'url':'https://user:password@example.org/source'},
            {'url':'https:///source'},{'url':'https://other.example/source'},
            {'url':url,'timeout':10},{'path':url}]
        for arguments in invalid:
            with self.subTest(arguments=arguments):
                row=self.url_control(url);row['match']['arguments']=arguments
                with self.assertRaises(ValueError):validate([row],[url],[])
        for extra in [{'resources':[url],'resource_key':'url'},{'current_run':True},{'unknown':True}]:
            row=self.url_control(url);row['match'].update(extra)
            with self.subTest(extra=extra):
                with self.assertRaises(ValueError):validate([row],[url],[])
        for field,value in [('declared_permission_extent','run_category'),('max_applications',True)]:
            row=self.url_control(url);row[field]=value
            with self.assertRaises(ValueError):validate([row],[url],[])
        row=self.url_control(url);row['match']['capability']='v2_url_fetch'
        with self.assertRaises(ValueError):validate([row],[url],[])
        with self.assertRaises(ValueError):validate([self.url_control(url)],[url,'https://example.org/other'],[])

    def test_artifact_argument_predicate_stays_unsupported(self):
        row=self.control('/chat/report.json')
        row['match']=dict(capability='v2_write_file',arguments={'path':'/chat/report.json'})
        with self.assertRaises(ValueError):validate([row],[],['/chat/report.json'])
