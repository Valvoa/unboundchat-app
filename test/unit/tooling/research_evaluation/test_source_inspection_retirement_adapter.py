# SPDX-License-Identifier: MIT
"""Negative serializer tests with a real child, not namespace/source positives."""
import json
from pathlib import Path
import shutil
import subprocess
import sys
import unittest
from unittest.mock import patch

sys.path.insert(0,str(Path(__file__).resolve().parents[4]/'tool/research_evaluation'))
import source_inspection_evidence as inspection


class RetainedAdapterTest(unittest.TestCase):
    def test_actual_absent_malformed_truncated_oversized_false_ack_keeps_same_owner(self):
        real=subprocess.Popen
        for raw in [None,'{','{"contract":','x'*16385,'{}']:
            captured=[]
            def counterparty(command,*args,**kwargs):
                output=Path(command[command.index('--output')+1])
                script='from pathlib import Path\np=Path('+repr(str(output.parent/'namespace-owner'))+')\np.mkdir()\n'
                if raw is not None:script+='(p/"namespace-retired.json").write_text('+repr(raw)+')\n'
                process=real([sys.executable,'-I','-c',script],**kwargs)
                captured.append(process)
                return process
            # Profile stubs cannot produce positive admission; every actual
            # physical counterparty emits absent/invalid retirement evidence.
            with self.subTest(raw_bytes=None if raw is None else len(raw)), \
                    patch('source_inspection_document_profile.read_profile',return_value={}), \
                    patch('source_inspection_document_profile.validate_profile',return_value=({},None)), \
                    patch('subprocess.Popen',new=counterparty):
                with self.assertRaises(inspection.SourceInspectionRetirementUncertain) as e:
                    inspection._reproduce_document_external_profile('/unused',{}, {},'/unused','0'*64,'/unused')
                error=e.exception
                self.assertIs(error.process,captured[0]);self.assertEqual(error.process.returncode,0)
                self.assertTrue(Path(error.evidence_path).is_dir());self.assertIsNotNone(error.primary)
                # Explicit external fixture teardown AFTER the negative proves
                # retention and the only real child is joined; no fake cleanup.
                shutil.rmtree(error.evidence_path)


if __name__=='__main__':unittest.main()
