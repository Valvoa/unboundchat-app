# SPDX-License-Identifier: MIT
import errno
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

sys.path.insert(0,str(Path(__file__).resolve().parents[4]/'tool/research_evaluation'))
from source_inspection_owner import run_namespace, RetirementUncertain
from source_inspection_evidence import _document_retired


class ProcessIdentityReadTest(unittest.TestCase):
    def test_absent_proc_read_errnos_are_absence(self):
        import source_inspection_owner as owner
        for reading_seam,absent in ((owner._start_identity,None),(owner._direct_children,[])):
            for code in (errno.ENOENT, errno.ESRCH):
                with self.subTest(seam=reading_seam.__name__,errno=code):
                    original=OSError(code,'controlled original process absent')
                    with patch.object(Path,'read_text',side_effect=original) as reading:
                        self.assertEqual(reading_seam(123456),absent)
                    reading.assert_called_once_with()

    def test_other_proc_read_errors_preserve_original_uncertainty(self):
        import source_inspection_owner as owner
        for reading_seam in (owner._start_identity,owner._direct_children):
            for code in (errno.EACCES, errno.EIO, errno.EINVAL):
                with self.subTest(seam=reading_seam.__name__,errno=code):
                    original=OSError(code,'controlled original process unreadable')
                    with patch.object(Path,'read_text',side_effect=original):
                        with self.assertRaises(OSError) as caught:
                            reading_seam(123456)
                    self.assertIs(caught.exception,original)

    def test_malformed_proc_read_does_not_become_absence(self):
        import source_inspection_owner as owner
        for raw in ('','truncated','123456 (controlled process) S 1 2\n'):
            with self.subTest(raw_length=len(raw)):
                with patch.object(Path,'read_text',return_value=raw):
                    with self.assertRaises(IndexError):
                        owner._start_identity(123456)
        for raw in ('not-a-pid','123456 invalid'):
            with self.subTest(children_raw_length=len(raw)):
                with patch.object(Path,'read_text',return_value=raw):
                    with self.assertRaises(ValueError):
                        owner._direct_children(123456)

    def test_valid_birth_keeps_final_parenthesis_field_selection(self):
        import source_inspection_owner as owner
        fields=['S']+['0']*18+['24680']+['0']*30
        raw='123456 (controlled process (nested)) '+' '.join(fields)+'\n'
        with patch.object(Path,'read_text',return_value=raw):
            self.assertEqual(owner._start_identity(123456),'24680')

    def test_valid_children_keep_original_pid_selection(self):
        import source_inspection_owner as owner
        for raw,expected in (('',[]),('123456 234567\n',[123456,234567])):
            with self.subTest(child_count=len(expected)):
                with patch.object(Path,'read_text',return_value=raw):
                    self.assertEqual(owner._direct_children(123456),expected)

class ProcRetirementRaceTest(unittest.TestCase):
    def test_disappeared_proc_entries_are_absent_for_only_enoent_and_esrch(self):
        import source_inspection_owner as owner
        for reader, absent in ((owner._start_identity, None), (owner._direct_children, [])):
            for code in (errno.ENOENT, errno.ESRCH, errno.EACCES, errno.EIO):
                failure=OSError(code, 'controlled proc read failure')
                with self.subTest(reader=reader.__name__, errno=code), patch.object(Path, 'read_text', side_effect=failure):
                    if code in (errno.ENOENT, errno.ESRCH):
                        self.assertEqual(reader(424242), absent)
                    else:
                        with self.assertRaises(OSError) as caught:
                            reader(424242)
                        self.assertIs(caught.exception, failure)

    def test_retirement_does_not_wait_on_disappeared_or_reused_pid(self):
        import source_inspection_owner as owner
        for current in (ProcessLookupError(errno.ESRCH, 'controlled process disappeared'),
                        '424242 (controlled comm) ' + ' '.join(['S'] + ['0'] * 18 + ['101'])):
            with self.subTest(current_type=type(current).__name__), patch.object(owner, '_direct_children', return_value=[]), patch.object(Path, 'read_text', **({'side_effect':current} if isinstance(current, BaseException) else {'return_value':current})), patch.object(os, 'waitpid') as wait:
                self.assertEqual(owner._reap_namespace({424242:'100'}, {}, '99', time.monotonic()+1), [])
                wait.assert_not_called()

    def test_malformed_proc_data_does_not_become_absence(self):
        import source_inspection_owner as owner
        for reader, raw, error in ((owner._start_identity, 'incomplete', IndexError),
                                   (owner._direct_children, 'invalid-pid', ValueError)):
            with self.subTest(reader=reader.__name__), patch.object(Path, 'read_text', return_value=raw), self.assertRaises(error):
                reader(424242)


def children(pid):
    try:
        direct=[int(x) for x in Path(f'/proc/{pid}/task/{pid}/children').read_text().split()]
    except FileNotFoundError:
        return []
    return direct+[descendant for child in direct for descendant in children(child)]


class RetirementAckTest(unittest.TestCase):
    def test_absent_malformed_truncated_oversized_and_false_ack_refuse(self):
        with tempfile.TemporaryDirectory() as d:
            root=Path(d);p=root/'namespace-owner';p.mkdir();f=p/'namespace-retired.json'
            self.assertIsNone(_document_retired(root))
            for raw in [b'{',b'{"contract":',b'x'*16385,b'{}',b'{"namespace_tree_retired":false}']:
                f.write_bytes(raw)
                with self.subTest(raw_bytes=len(raw)),self.assertRaises((ValueError,TypeError)):
                    _document_retired(root)


@unittest.skipUnless(sys.platform.startswith('linux') and shutil.which('bwrap'),
                     'Requires existing Linux PID-namespace containment')
class NamespaceOwnerTest(unittest.TestCase):
    def setUp(self):
        self.owner=tempfile.TemporaryDirectory(prefix='document-owner-test-');self.addCleanup(self.owner.cleanup)
        self.root=Path(self.owner.name);self.evidence=self.root/'evidence';self.evidence.mkdir()
        self.state=self.root/'state';self.state.mkdir()
        self.script=self.root/'inside.py'

    def cmd(self,body):
        self.script.write_text(body)
        helper=Path(__file__).resolve().parents[4]/'tool/research_evaluation'
        cmd=[shutil.which('bwrap'),'--die-with-parent','--unshare-user','--unshare-net',
             '--unshare-pid','--cap-drop','ALL','--clearenv','--proc','/proc','--dev','/dev','--tmpfs','/tmp']
        for p in ['/usr','/lib','/lib64','/bin',str(helper),str(self.script)]:
            if Path(p).exists():cmd+=['--ro-bind',p,p]
        cmd+=['--bind',str(self.state),str(self.state),'--chdir','/tmp','--',str(Path(sys.executable).resolve()),'-I',str(self.script)]
        return cmd

    def test_post_spawn_receipt_enospc_retires_real_tree_and_preserves_primary(self):
        import errno
        import source_inspection_owner as owner
        for all_writes in (False, True):
            with self.subTest(all_receipt_writes_fail=all_writes):
                evidence=self.root/('all-writes' if all_writes else 'startup-only');evidence.mkdir()
                marker=self.state/('all-active' if all_writes else 'startup-active')
                body='import os,pathlib,time\nc=os.fork()\nif c==0:\n os.setsid();time.sleep(30);os._exit(0)\npathlib.Path('+repr(str(marker))+').write_text(str(c))\ntime.sleep(30)\n'
                command=self.cmd(body);real_spawn=subprocess.Popen;real_write=owner._write
                captured={};primary=OSError(errno.ENOSPC,'controlled receipt storage exhausted')
                foreign=real_spawn([str(Path(sys.executable).resolve()),'-c','import time;time.sleep(30)'])
                def spawn(*args,**kwargs):
                    process=real_spawn(*args,**kwargs);captured['process']=process;return process
                def write(path,value):
                    if path.name=='owner-started.json':
                        deadline=time.monotonic()+2
                        while not marker.exists() and time.monotonic()<deadline:time.sleep(.005)
                        self.assertTrue(marker.exists())
                        captured['identities']={pid:owner._start_identity(pid) for pid in children(captured['process'].pid)}
                        raise primary
                    if all_writes:raise primary
                    return real_write(path,value)
                try:
                    with patch.object(owner,'_write',new=write),patch('subprocess.Popen',new=spawn):
                        with self.assertRaises(RetirementUncertain if all_writes else OSError) as caught:
                            run_namespace(command,evidence,computation_seconds=2)
                    if all_writes:
                        self.assertIs(caught.exception.primary,primary)
                        self.assertIs(caught.exception.process,captured['process'])
                        self.assertEqual(caught.exception.known_identities,captured['identities'])
                    else:
                        self.assertIs(caught.exception,primary)
                        self.assertFalse(json.loads((evidence/'failure-retired.json').read_bytes())['admission'])
                    self.assertIsNotNone(captured['process'].returncode)
                    self.assertFalse(Path(f'/proc/{captured["process"].pid}').exists())
                    self.assertGreaterEqual(len(captured['identities']),3)
                    for pid,identity in captured['identities'].items():self.assertNotEqual(owner._start_identity(pid),identity)
                    self.assertIsNone(foreign.poll())
                    self.assertFalse((evidence/'namespace-retired.json').exists())
                finally:
                    foreign.terminate();foreign.wait(timeout=3)

    def test_final_ack_write_failure_keeps_same_retired_owner(self):
        import errno
        import source_inspection_owner as owner
        primary=OSError(errno.ENOSPC,'controlled final acknowledgement storage failure')
        actual_write=owner._write
        def write(path,value):
            if path.name=='namespace-retired.json':raise primary
            return actual_write(path,value)
        with patch.object(owner,'_write',new=write),self.assertRaises(RetirementUncertain) as caught:
            run_namespace(self.cmd('pass\n'),self.evidence,computation_seconds=2)
        self.assertIs(caught.exception.primary,primary)
        self.assertIsNotNone(caught.exception.process.returncode)
        self.assertFalse(Path(f'/proc/{caught.exception.process.pid}').exists())
        self.assertFalse((self.evidence/'namespace-retired.json').exists())

    def test_fast_reap_with_absent_proc_identity_is_not_false_uncertainty(self):
        with patch('source_inspection_owner._start_identity',return_value=None):
            r=run_namespace(self.cmd('pass\n'),self.evidence,computation_seconds=2)
        self.assertTrue(r['namespace_tree_retired']);self.assertTrue(r['direct_child_reaped'])

    def test_held_retirement_retains_owner_and_never_publishes_success(self):
        def held(_process,_deadline):raise TimeoutError('controlled held retirement verification')
        with self.assertRaises(RetirementUncertain) as e:
            run_namespace(self.cmd('pass\n'),self.evidence,computation_seconds=2,wait_retired=held)
        self.assertEqual(e.exception.evidence_path,str(self.evidence))
        self.assertFalse((self.evidence/'namespace-retired.json').exists())
        self.assertFalse(json.loads((self.evidence/'retirement-uncertain.json').read_bytes())['namespace_tree_retired'])

    def test_later_pdf_and_setsid_descendant_retired_foreign_sentinel_untouched(self):
        # Operator fixture is fixed/external, not task code or a PDF parser claim.
        operator=self.state/'pdf-operator'
        operator.write_text('#!'+str(Path(sys.executable).resolve())+'\nimport json,os,pathlib,sys,time\n'
            'if sys.argv[1:]==["-v"]:\n print("controlled PDF lifetime",file=sys.stderr);sys.exit(0)\n'
            'state=pathlib.Path('+repr(str(self.state))+')\n'
            'count=state/"count";n=int(count.read_text())+1 if count.exists() else 1;count.write_text(str(n))\n'
            'if n==1:\n pathlib.Path(sys.argv[-1]).write_text("complete controlled first output");sys.exit(0)\n'
            'child=os.fork()\nif child==0:\n os.setsid();time.sleep(30);sys.exit(0)\n'
            'state.joinpath("later-pdf.json").write_text(json.dumps(dict(pid=os.getpid(),escaped_child=child,temp_source=sys.argv[-2])))\n'
            'time.sleep(30)\n')
        operator.chmod(0o700);digest=hashlib.sha256(operator.read_bytes()).hexdigest()
        helper=Path(__file__).resolve().parents[4]/'tool/research_evaluation'
        body='import sys,pathlib\nsys.path.insert(0,'+repr(str(helper))+')\nfrom document_source_reproduction import ApprovedPdfTool,reproduce\n'
        body+='tool=ApprovedPdfTool(pathlib.Path('+repr(str(operator))+'),'+repr(digest)+',"controlled PDF lifetime","explicit controlled lifetime fixture")\n'
        body+='for n in range(2):reproduce("pdf_poppler_layout_full_utf8",b"%PDF-controlled parent",expected_parent_sha256='+repr(hashlib.sha256(b'%PDF-controlled parent').hexdigest())+',expected_output_sha256='+repr(hashlib.sha256(b'complete controlled first output').hexdigest())+',pdf_tool=tool)\n'
        captured={}
        def observe():
            deadline=time.monotonic()+2
            while time.monotonic()<deadline:
                if (self.state/'later-pdf.json').exists() and (self.evidence/'owner-started.json').exists():
                    owner=json.loads((self.evidence/'owner-started.json').read_bytes())
                    captured['pids']=children(owner['owned_pid'])
                    captured['operator_pids']=[p for p in captured['pids'] if str(operator).encode() in Path(f'/proc/{p}/cmdline').read_bytes()]
                    captured['temporary_source_present']=any(Path(f'/proc/{p}/root'+json.loads((self.state/'later-pdf.json').read_bytes())['temp_source']).exists() for p in captured['operator_pids'])
                    return
                time.sleep(0.01)
        foreign=subprocess.Popen([str(Path(sys.executable).resolve()),'-c','import time;time.sleep(30)'])
        thread=threading.Thread(target=observe);thread.start()
        try:
            r=run_namespace(self.cmd(body),self.evidence,computation_seconds=1)
            thread.join(2)
            self.assertTrue(r['timed_out']);self.assertTrue(r['namespace_tree_retired'])
            self.assertEqual((self.state/'count').read_text(),'2')
            self.assertGreaterEqual(len(captured['operator_pids']),2)
            self.assertTrue(captured['temporary_source_present'])
            for pid in captured['pids']:
                status=Path(f'/proc/{pid}/status')
                state='absent' if not status.exists() else ';'.join(x for x in status.read_text().splitlines() if x.startswith(('Name:','State:','PPid:','NSpid:')))
                self.assertFalse(Path(f'/proc/{pid}').exists(),str(pid)+':'+state)
            self.assertIsNone(foreign.poll())
        finally:
            foreign.terminate();foreign.wait(timeout=3)
            thread.join(2)


if __name__=='__main__':unittest.main()
