# SPDX-License-Identifier: MIT
"""Exact-file authority and native persistence chain adversarial controls."""
import hashlib
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from persisted_result_observation import CONTRACT, OwnedSpillCopies, read_owned, digest
from network_delivery_ack import DeliveryAcks


class SpillTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.spill = self.root / 'profile/cache/spillover'
        self.spill.mkdir(parents=True)
        self.workspace = self.root / 'workspace'
        self.workspace.mkdir()
        self.path = self.spill / 'actual-1.txt'
        self.path.write_text('alpha\nbeta\ngamma')
        self.data, self.identity = read_owned(self.path, self.spill)
        self.observation = dict(contract=CONTRACT, tool_call_id='actual-1',
            spill=self.identity, native_functions={})
        self.registry = OwnedSpillCopies(self.spill, self.workspace)

    def test_exact_copy_and_real_result_binding(self):
        entry = self.registry.register(self.observation)
        mapped = self.registry.before_read(str(self.path))
        self.assertEqual(Path(mapped).read_bytes(), self.data)
        result = json.dumps(dict(content='2|beta\n3|gamma'))
        receipt = self.registry.after_read(str(self.path),dict(offset=2,limit=2),result,'read-2')
        self.assertTrue(receipt['genuine_native_read'])
        self.assertEqual(receipt['copy_identity'], entry['copy'])
        self.assertFalse(receipt['nested_native_path_supported'])

    def test_missing_outside_symlink_and_oversized_files_refused(self):
        outside = self.root/'outside.txt'; outside.write_text('outside')
        for path in (outside,self.spill/'missing.txt'):
            with self.assertRaises((ValueError,OSError)):read_owned(path,self.spill)
        link=self.spill/'link.txt';link.symlink_to(self.path)
        with self.assertRaises(OSError):read_owned(link,self.spill)
        directory=self.spill/'directory';directory.mkdir()
        with self.assertRaises(ValueError):read_owned(directory,self.spill)
        large=self.spill/'large';large.write_bytes(b'x'*(8*1024*1024+1))
        with self.assertRaises(ValueError):read_owned(large,self.spill)

    def test_duplicate_modified_replaced_and_deleted_copy_refused(self):
        entry=self.registry.register(self.observation)
        with self.assertRaises(ValueError):self.registry.register(self.observation)
        copy=Path(entry['copy']['path']);copy.write_text('modified')
        with self.assertRaises(ValueError):self.registry.before_read(str(self.path))
        copy.unlink();copy.write_bytes(self.data)
        with self.assertRaises(ValueError):self.registry.before_read(str(self.path))
        copy.unlink()
        with self.assertRaises(OSError):self.registry.before_read(str(self.path))

    def test_original_changes_and_unregistered_reads_refused(self):
        self.registry.register(self.observation)
        with self.assertRaises(ValueError):self.registry.before_read(str(self.spill/'sibling.txt'))
        self.path.write_text('changed')
        with self.assertRaises(ValueError):self.registry.before_read(str(self.path))

    def test_changed_native_content_never_credited(self):
        self.registry.register(self.observation)
        with self.assertRaises(ValueError):self.registry.after_read(str(self.path),{},json.dumps({'content':'1|spoof'}),'read-2')
        self.assertEqual(self.registry.receipts,[])

    def test_replaced_copy_directory_cannot_redirect_parent_writes(self):
        destination=self.root/'outside';destination.mkdir()
        self.registry.root.rmdir();self.registry.root.symlink_to(destination,target_is_directory=True)
        with self.assertRaises(OSError):self.registry.register(self.observation)
        self.assertEqual(list(destination.iterdir()),[])

    def test_policy_requires_private_exact_read_and_rejects_mutations(self):
        from filesystem_policy import EvaluationFilesystemPolicy
        entry=self.registry.register(self.observation)
        policy=EvaluationFilesystemPolicy(self.workspace,self.root/'corpus',contained_dispatch=True)
        path=entry['copy']['path']
        for name in ('read_file','write_file','patch','search_files','file_manage'):
            self.assertIsNotNone(policy.refusal(name,{'path':path}))
        with policy.verified_owned_read(entry['copy']):
            self.assertIsNone(policy.refusal('read_file',{'path':path}))
            self.assertIsNotNone(policy.refusal('write_file',{'path':path}))
        self.assertIsNotNone(policy.refusal('read_file',{'path':path}))

    def test_delivery_requires_actual_guardrail_then_exact_persistence_and_wire(self):
        raw='raw';output='native persisted wrapper';wire='fenced '+output
        tracker=DeliveryAcks('actual-epoch')
        tracker.record(public_call=1,tool_call_id='actual-1',raw_result=raw,serialized_content='fenced raw')
        observation=dict(contract=CONTRACT,tool_call_id='actual-1',input_digest=digest(raw),
            output=output,output_digest=digest(output),serialized_result_digest=digest(wire))
        with self.assertRaises(ValueError):tracker.observe_persisted_transform(observation)
        tracker.observe_guardrail_transform('actual-1',raw,raw,'fenced raw')
        with self.assertRaises(ValueError):tracker.observe_persisted_transform(dict(observation,input_digest='0'*64))
        tracker.observe_persisted_transform(observation)
        with self.assertRaises(ValueError):tracker.observe_persisted_transform(observation)
        with self.assertRaises(ValueError):tracker.observed_messages([{'role':'tool','tool_call_id':'actual-1','content':'spoof'}])
        ack=tracker.observed_messages([{'role':'tool','tool_call_id':'actual-1','content':wire}])[0]
        with self.assertRaises(ValueError):tracker.verify(dict(ack,epoch='wrong'))
        tracker.verify(ack,serialize=lambda value,identity:'fenced '+value)
        with self.assertRaises(ValueError):tracker.verify(ack)


if __name__ == '__main__':
    unittest.main()
