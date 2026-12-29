# SPDX-License-Identifier: MIT
"""Opt-in v6 ownership. The canonical ledger precedes recoverable sidecars."""
from __future__ import annotations
import hashlib
import json
import os
from pathlib import Path
from codex_reasoner import ReasonerFailure, private_json, TRANSPORT_VERSION as INFERENCE_ADAPTER_VERSION

TRANSPORT_VERSION = 'structured_argument_fields_v6_owned_native_auxiliary'


def json_digest(value):
    return hashlib.sha256(json.dumps(value, ensure_ascii=False).encode()).hexdigest()


def durable_json(path: Path, value):
    # A reservation must survive a process crash before its recoverable sidecars.
    private_json(path, value)
    descriptor = os.open(path.parent, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def read_bound(path: Path, limit=65536):
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        with os.fdopen(descriptor, 'rb') as stream:
            import stat
            if not stat.S_ISREG(os.fstat(stream.fileno()).st_mode):
                raise ReasonerFailure('owned_sidecar_not_regular')
            raw = stream.read(limit+1)
    except OSError as error:
        raise ReasonerFailure('owned_sidecar_read_refused') from error
    if len(raw)>limit:raise ReasonerFailure('owned_sidecar_byte_bound')
    return raw


class OwnedRequestProfile:
    """Wire phase admission is not native consent/source/phase provenance proof."""
    transport_version=TRANSPORT_VERSION

    def __init__(self, *, phases=('main','compression')):
        if not isinstance(phases,(tuple,list,set,frozenset)) or not all(isinstance(p,str) for p in phases):
            raise ReasonerFailure('owned_request_phase_declaration')
        self.phases=frozenset(phases)
        if not self.phases or len(self.phases)!=len(phases) or not self.phases <= {'main','compression','aux_ocr','aux_ui'}:
            raise ReasonerFailure('owned_request_phase_declaration')

    def admit(self,directory:Path,envelope:dict,raw:bytes):
        if set(envelope)!={'version','run_id','sequence','operation','payload'} or type(envelope.get('version')) is not int or envelope['version']!=1:
            raise ReasonerFailure('owned_request_envelope_shape')
        payload=envelope['payload'];kind=payload.get('request_kind')
        if payload.get('reasoner_transport')!=self.transport_version:
            raise ReasonerFailure('owned_request_transport_mismatch')
        if not isinstance(kind,str) or kind not in self.phases:
            raise ReasonerFailure('owned_request_phase_not_declared')
        if kind!='main' and payload.get('tools')!=[]:
            raise ReasonerFailure('owned_auxiliary_tools_not_empty')
        if (payload.get('run_id')!=envelope['run_id'] or
                type(payload.get('model_request_seq')) is not int or
                payload.get('model_request_seq')!=envelope['sequence']):
            raise ReasonerFailure('owned_request_payload_identity')
        return OwnedRequest(directory,envelope,hashlib.sha256(raw).hexdigest())

    def reconcile(self,directory:Path,entries:list,run_id):
        """Never replay admitted work, including a crash before its settlement."""
        if not isinstance(entries, list) or (entries and (not isinstance(run_id, str) or not run_id)):
            raise ReasonerFailure('owned_ledger_shape_invalid')
        expected_paths=set()
        expected_responses=set()
        for index,entry in enumerate(entries,1):
            if not isinstance(entry, dict):
                raise ReasonerFailure('owned_ledger_shape_invalid')
            if entry.get('sequence')!=index or type(entry.get('sequence')) is not int:
                raise ReasonerFailure('owned_ledger_sequence_invalid')
            if entry.get('owned_state')!='settled':
                raise ReasonerFailure('owned_interrupted_request_unreconciled')
            request=directory/f'model-{index:06d}.request.json'
            digest=hashlib.sha256(read_bound(request,36*1024*1024)).hexdigest()
            if digest!=entry.get('request_sha256'):
                raise ReasonerFailure('owned_committed_request_changed')
            owner=OwnedRequest(directory,{'run_id':run_id,'sequence':index},digest)
            ack=entry.get('retirement_ack')
            owner.validate_ack(ack,failure=entry.get('failure'))
            if json_digest(ack)!=entry.get('retirement_ack_sha256'):
                raise ReasonerFailure('owned_ledger_ack_digest_invalid')
            owner.publish_ack(ack)
            expected_paths.add(owner.ack_path.name)
            response=entry.get('response')
            if entry.get('failure')=='own_model_cancelled':
                if response is not None:raise ReasonerFailure('owned_cancel_has_response')
            else:
                if not isinstance(response,dict) or response.get('sequence')!=index or response.get('run_id')!=run_id or response.get('operation')!='model_response':
                    raise ReasonerFailure('owned_ledger_response_invalid')
                path=directory/f'model-{index:06d}.response.json'
                expected_responses.add(path.name)
                if (path.exists() or path.is_symlink()) and read_bound(path,1048576)!=json.dumps(response,ensure_ascii=False).encode():
                    raise ReasonerFailure('owned_response_changed')
                if not path.exists():durable_json(path,response)
        if any(p.name not in expected_responses for p in directory.glob('model-*.response.json')):
            raise ReasonerFailure('owned_stale_response')
        if any(p.name not in expected_paths for p in directory.glob('model-*.retired.json')):
            raise ReasonerFailure('owned_stale_retirement_ack')

    def is_retired(self,request:Path,entries:list)->bool:
        entry=next((e for e in entries if request.name==f"model-{e['sequence']:06d}.request.json"),None)
        if entry is None:
            if request.with_name(request.name.replace('.request.json','.retired.json')).exists():
                raise ReasonerFailure('owned_stale_retirement_ack')
            return False
        return entry.get('owned_state')=='settled'


class OwnedRequest:
    def __init__(self,directory:Path,envelope:dict,digest:str):
        self.directory=directory;self.run_id=envelope['run_id'];self.sequence=envelope['sequence'];self.digest=digest
        self.stem=f'model-{self.sequence:06d}'
        self.ack_path=directory/(self.stem+'.retired.json')

    def cancelled(self)->bool:
        path=self.directory/(self.stem+'.cancel.json')
        if not path.exists() and not path.is_symlink():return False
        try:value=json.loads(read_bound(path))
        except (ValueError,UnicodeDecodeError) as error:raise ReasonerFailure('owned_cancel_invalid_json') from error
        expected={'version':1,'run_id':self.run_id,'sequence':self.sequence,'operation':'model_cancel','request_sha256':self.digest}
        if not isinstance(value,dict) or type(value.get('version')) is not int or type(value.get('sequence')) is not int or value!=expected:
            raise ReasonerFailure('owned_cancel_identity_mismatch')
        return True

    def retirement(self,trace:Path,*,failure):
        try:value=json.loads(read_bound(trace/'execution.json'))
        except (ValueError,UnicodeDecodeError,ReasonerFailure) as error:
            raise ReasonerFailure('owned_retirement_evidence_missing') from error
        if not isinstance(value, dict):
            raise ReasonerFailure('owned_retirement_evidence_invalid')
        pid=value.get('owned_pid');reaped=value.get('direct_child_reaped');started=value.get('child_started')
        if started is False and pid is None and reaped is False and value.get('returncode') is None and failure is not None:
            state='no_child_started'
        elif started is True and type(pid) is int and pid>1 and reaped is True and type(value.get('returncode')) is int:
            try:os.kill(pid,0)
            except ProcessLookupError:pass
            except OSError as error:
                raise ReasonerFailure('owned_child_identity_unverifiable') from error
            else:raise ReasonerFailure('owned_direct_child_still_present')
            state='direct_child_reaped'
        else:raise ReasonerFailure('owned_retirement_evidence_invalid')
        ack={'version':1,'run_id':self.run_id,'sequence':self.sequence,'operation':'model_retired',
             'request_sha256':self.digest,'transport':TRANSPORT_VERSION,'retirement_state':state,
             'direct_child_reaped':reaped,'owned_pid':pid,'returncode':value.get('returncode'),
             'failure':failure,'descendant_retirement':'not_credited_by_this_ack',
             'inference_adapter_transport':value.get('transport')}
        return ack

    def validate_ack(self, value, *, failure):
        identity = {
            'version': 1, 'run_id': self.run_id, 'sequence': self.sequence,
            'operation': 'model_retired', 'request_sha256': self.digest,
            'transport': TRANSPORT_VERSION, 'failure': failure,
            'descendant_retirement': 'not_credited_by_this_ack',
        }
        keys = set(identity) | {
            'retirement_state', 'direct_child_reaped', 'owned_pid',
            'returncode', 'inference_adapter_transport',
        }
        if (not isinstance(value, dict) or set(value) != keys or
                type(value['version']) is not int or
                type(value['sequence']) is not int or
                any(value[key] != expected for key, expected in identity.items()) or
                value['inference_adapter_transport'] not in (None, INFERENCE_ADAPTER_VERSION)):
            raise ReasonerFailure('owned_retirement_ack_identity_invalid')
        if value['retirement_state'] == 'no_child_started':
            valid = (value['direct_child_reaped'] is False and
                     value['owned_pid'] is None and value['returncode'] is None and
                     isinstance(failure, str) and bool(failure))
        else:
            valid = (value['retirement_state'] == 'direct_child_reaped' and
                     value['direct_child_reaped'] is True and
                     type(value['owned_pid']) is int and value['owned_pid'] > 1 and
                     type(value['returncode']) is int)
        if not valid:
            raise ReasonerFailure('owned_retirement_ack_evidence_invalid')

    def publish_ack(self,ack):
        if self.ack_path.exists() or self.ack_path.is_symlink():
            if read_bound(self.ack_path)!=json.dumps(ack,ensure_ascii=False).encode():
                raise ReasonerFailure('owned_retirement_ack_changed')
        else:durable_json(self.ack_path,ack)
