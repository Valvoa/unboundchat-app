# SPDX-License-Identifier: MIT
"""Operator-owned fixed document profile validation, never manifest commands."""
import hashlib
import json
import os
from pathlib import Path
import re
import stat

from document_source_reproduction import ApprovedPdfTool
from source_inspection_documents import PROFILE, PARENT_KEYS, _rows

BASE_KEYS = {'version','profile','python','python_sha256','helper_sha256','resolver_sha256','task_sha256','boundary_sha256'}
DOCUMENT_KEYS = BASE_KEYS | {'document_module_sha256','graph_module_sha256','profile_module_sha256',
    'representation_module_sha256','owner_module_sha256','namespace_tool','namespace_owner_contract','pdf_tool','raw_parent_bindings'}
PDF_KEYS = {'executable','executable_sha256','version_response','operator_authority_receipt'}


def _fail(reason):
    raise ValueError('source_inspection_document_profile_' + reason)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def bounded_file(path, maximum, *, follow=False):
    descriptor=os.open(path,os.O_RDONLY | (0 if follow else os.O_NOFOLLOW))
    with os.fdopen(descriptor,'rb') as stream:
        before=os.fstat(stream.fileno())
        if not stat.S_ISREG(before.st_mode) or before.st_size>maximum:
            _fail('file_bound')
        data=stream.read(maximum+1)
        after=os.fstat(stream.fileno())
    identity=lambda s:(s.st_dev,s.st_ino,s.st_size,s.st_mtime_ns,s.st_ctime_ns)
    if len(data)>maximum or identity(before)!=identity(after) or identity(after)!=identity(os.stat(path,follow_symlinks=follow)):
        _fail('file_changed')
    return data


def validate_profile(profile, *, manifest, boundary, helper, pinned_python, validate_tool=False):
    if (not isinstance(profile,dict) or set(profile)!=DOCUMENT_KEYS or type(profile['version']) is not int
            or profile['version']!=2 or profile['profile']!=PROFILE or profile['python']!=pinned_python):
        _fail('shape')
    for key in DOCUMENT_KEYS:
        if key.endswith('_sha256') and (not isinstance(profile[key],str) or not re.fullmatch('[0-9a-f]{64}',profile[key])):
            _fail('pin_shape')
    _rows(profile['raw_parent_bindings'],PARENT_KEYS)
    namespace=profile['namespace_tool']
    if (profile['namespace_owner_contract'] != 'bounded_document_namespace_owner_v1'
            or not isinstance(namespace,dict) or set(namespace) != {'executable','executable_sha256'}
            or not isinstance(namespace['executable'],str) or not Path(namespace['executable']).is_absolute()
            or not isinstance(namespace['executable_sha256'],str)
            or not re.fullmatch('[0-9a-f]{64}',namespace['executable_sha256'])):
        _fail('namespace_owner_shape')
    ns=Path(namespace['executable'])
    if ns.is_symlink() or not os.access(ns,os.X_OK) or sha(bounded_file(ns,64*1024*1024))!=namespace['executable_sha256']:
        _fail('namespace_tool_pin')
    pdf=profile['pdf_tool']
    if (not isinstance(pdf,dict) or set(pdf)!=PDF_KEYS or not isinstance(pdf['executable'],str)
            or not Path(pdf['executable']).is_absolute() or not isinstance(pdf['executable_sha256'],str)
            or not re.fullmatch('[0-9a-f]{64}',pdf['executable_sha256'])
            or any(not isinstance(pdf[k],str) or not 1<=len(pdf[k])<=4096 or '\x00' in pdf[k]
                for k in ('version_response','operator_authority_receipt'))):
        _fail('pdf_authority')
    helper=Path(helper)
    files={
        'task_sha256':(Path(manifest),4*1024*1024,False),
        'boundary_sha256':(Path(boundary),4*1024*1024,False),
        'python_sha256':(Path(pinned_python),64*1024*1024,True),
        'helper_sha256':(helper,1024*1024,False),
        'resolver_sha256':(helper.with_name('fixture_blobs.py'),1024*1024,False),
        'document_module_sha256':(helper.with_name('document_source_reproduction.py'),1024*1024,False),
        'graph_module_sha256':(helper.with_name('source_inspection_documents.py'),1024*1024,False),
        'profile_module_sha256':(helper.with_name('source_inspection_document_profile.py'),1024*1024,False),
        'representation_module_sha256':(helper.with_name('source_representation.py'),1024*1024,False),
        'owner_module_sha256':(helper.with_name('source_inspection_owner.py'),1024*1024,False),
    }
    actual={key:sha(bounded_file(path,maximum,follow=follow)) for key,(path,maximum,follow) in files.items()}
    if any(profile[key]!=digest for key,digest in actual.items()):
        _fail('binding')
    executable=Path(pdf['executable'])
    if executable.is_symlink() or sha(bounded_file(executable,64*1024*1024))!=pdf['executable_sha256']:
        _fail('pdf_tool_pin')
    tool=ApprovedPdfTool(executable,pdf['executable_sha256'],pdf['version_response'],pdf['operator_authority_receipt'])
    if validate_tool:
        tool.validate()
    actual['namespace_tool_executable_sha256']=namespace['executable_sha256']
    return actual,tool


def read_profile(path, expected):
    if not isinstance(expected,str) or not re.fullmatch('[0-9a-f]{64}',expected):
        _fail('digest')
    raw=bounded_file(path,16384)
    if sha(raw)!=expected:
        _fail('digest')
    return json.loads(raw)
