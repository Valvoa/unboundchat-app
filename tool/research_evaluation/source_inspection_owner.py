# SPDX-License-Identifier: MIT
"""Fixed document-preprocessing namespace owner; no task-selected commands.

The 30-second computation window includes both independent reproductions and all
PDF version probes. Five additional seconds are reserved ONLY for retirement.
"""
import argparse
import errno
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import time

CONTRACT = 'bounded_document_namespace_owner_v1'
COMPUTATION_SECONDS = 30
RETIREMENT_SECONDS = 5
MAX_MANIFEST = 4 * 1024 * 1024


class RetirementUncertain(RuntimeError):
    def __init__(self, evidence_path, process=None, known=None, primary=None):
        self.process = process
        self.known_identities = dict(known or {})
        self.primary = primary
        self.evidence_path = str(evidence_path)
        super().__init__('source_inspection_namespace_retirement_uncertain:' + self.evidence_path)


def _sha(data):
    return hashlib.sha256(data).hexdigest()


def _write(path, value):
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, 'w', encoding='utf-8') as stream:
        json.dump(value, stream, sort_keys=True)
        stream.write('\n')
        stream.flush()
        os.fsync(stream.fileno())


def _start_identity(pid):
    try:
        # comm may contain spaces; field22 follows the final right parenthesis.
        return Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()[19]
    except OSError as error:
        # Linux can report ESRCH when a process exits after procfs lookup.
        # Only confirmed disappearance is absence; unreadable identity fails.
        if error.errno in (errno.ENOENT, errno.ESRCH):
            return None
        raise


def _direct_children(pid):
    try:
        return [int(value) for value in Path(f'/proc/{pid}/task/{pid}/children').read_text().split()]
    except OSError as error:
        if error.errno in (errno.ENOENT, errno.ESRCH):
            return []
        raise


def _descendants(pid):
    direct=_direct_children(pid)
    return direct+[child for current in direct for child in _descendants(current)]


def _subreaper():
    import ctypes
    if not sys.platform.startswith('linux'):
        raise RuntimeError('source_inspection_linux_owner_required')
    library=ctypes.CDLL(None,use_errno=True)
    prior=ctypes.c_int()
    if library.prctl(37,ctypes.byref(prior),0,0,0)!=0 or library.prctl(36,1,0,0,0)!=0:
        raise OSError(ctypes.get_errno(),'source_inspection_subreaper_failed')
    return library,prior.value


def _reap_namespace(known, baseline, monitor_start, deadline):
    """Specific-PID reap only; no waitpid(-1), no ambient child consumption."""
    newly_adopted=[]
    while True:
        for pid in _direct_children(os.getpid()):
            identity=_start_identity(pid)
            if baseline.get(pid)==identity or pid in known:
                continue
            # Dedicated supervisor creates NO other children in this interval.
            # A newly adopted child must postdate this owned namespace monitor.
            if identity is None or monitor_start is None or int(identity)<int(monitor_start):
                raise TimeoutError('source_inspection_adoption_identity_unproved')
            known[pid]=identity
            newly_adopted.append(dict(pid=pid,start_identity=identity))
        pending=[]
        for pid,identity in known.items():
            current=_start_identity(pid)
            if current is None or (identity is not None and current!=identity):
                continue
            pending.append(pid)
            try:
                os.waitpid(pid,os.WNOHANG)
            except ChildProcessError:
                # Still attached to a retiring inner parent, or already reaped
                # by it. Never consume any different process or PID identity.
                pass
        if not pending:
            return newly_adopted
        if time.monotonic()>=deadline:
            raise TimeoutError('source_inspection_namespace_descendant_unretired')
        time.sleep(min(0.01,max(0,deadline-time.monotonic())))


def run_namespace(command, evidence, *, computation_seconds=COMPUTATION_SECONDS,
                  retirement_seconds=RETIREMENT_SECONDS, wait_retired=None):
    """Internal test seam only; production CLI never accepts deadlines/commands."""
    started = time.monotonic()
    baseline={pid:_start_identity(pid) for pid in _direct_children(os.getpid())}
    library,prior_subreaper=_subreaper()
    try:
        process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL, env={}, start_new_session=True)
    except OSError:
        library.prctl(36,prior_subreaper,0,0,0)
        raise
    identity = None
    known = {}
    timed_out = False
    primary = None
    try:
        identity = _start_identity(process.pid)
        _write(evidence / 'owner-started.json', dict(contract=CONTRACT, owned_pid=process.pid,
            owned_start_identity=identity, computation_seconds=computation_seconds,
            retirement_seconds=retirement_seconds, namespace_tree_retired=False))
        try:
            process.wait(timeout=max(0.001, computation_seconds - (time.monotonic() - started)))
        except subprocess.TimeoutExpired:
            timed_out = True
    except BaseException as error:
        primary = error
    computation_elapsed = time.monotonic() - started
    retirement_started = time.monotonic()
    retirement_deadline = retirement_started + retirement_seconds
    retirement_error = None
    try:
        if identity is None:
            identity = _start_identity(process.pid)
        for pid in _descendants(process.pid):
            known[pid] = _start_identity(pid)
    except BaseException as error:
        retirement_error = error
        if primary is None:
            primary = error
    # Even failed identity/capture/receipt operations must retire the exact
    # process group created above. No receipt failure escapes this lifetime.
    if timed_out or primary is not None:
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        except BaseException as error:
            retirement_error = retirement_error or error
        try:
            process.wait(timeout=min(0.25, max(0.001, retirement_deadline - time.monotonic())))
        except subprocess.TimeoutExpired:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            except BaseException as error:
                retirement_error = retirement_error or error
        except BaseException as error:
            retirement_error = retirement_error or error
    adopted = []
    try:
        process.wait(timeout=max(0.001, retirement_deadline - time.monotonic()))
        adopted = _reap_namespace(known, baseline, identity, retirement_deadline)
        if wait_retired is not None:
            wait_retired(process, retirement_deadline)
        if identity is not None and _start_identity(process.pid) == identity:
            raise subprocess.TimeoutExpired(command, retirement_seconds)
    except BaseException as error:
        retirement_error = retirement_error or error
    finally:
        if library.prctl(36, prior_subreaper, 0, 0, 0) != 0:
            retirement_error = retirement_error or TimeoutError('source_inspection_subreaper_restore_failed')
    if retirement_error is not None:
        try:
            _write(evidence / 'retirement-uncertain.json', dict(contract=CONTRACT,
                owned_pid=process.pid, owned_start_identity=identity, timed_out=timed_out,
                namespace_tree_retired=False, primary_failure=type(primary or retirement_error).__name__))
        except BaseException:
            # The typed exception retains the same process and identities even
            # when the filesystem cannot persist any uncertainty descriptor.
            pass
        raise RetirementUncertain(evidence, process, known, primary or retirement_error) from retirement_error
    receipt = dict(contract=CONTRACT, owned_pid=process.pid, owned_start_identity=identity,
        computation_seconds=computation_seconds, retirement_seconds=retirement_seconds,
        timed_out=timed_out, namespace_tree_retired=True, direct_child_reaped=True,
        returncode=process.returncode, streams_settled=True,
        computation_elapsed_seconds=computation_elapsed,
        retirement_elapsed_seconds=time.monotonic()-retirement_started,
        captured_descendants=[dict(pid=pid,start_identity=start) for pid,start in known.items()],
        adopted_descendants=adopted,ambient_new_children_allowed=False)
    try:
        if primary is not None:
            # Confirmed failure retirement is distinct from an admission ACK.
            _write(evidence / 'failure-retired.json', dict(receipt,
                primary_failure=type(primary).__name__, admission=False))
        else:
            _write(evidence / 'namespace-retired.json', receipt)
    except BaseException as error:
        raise RetirementUncertain(evidence, process, known, primary or error) from error
    if primary is not None:
        raise primary
    return receipt


def _mount_inputs(task, manifest, boundary, profile_path):
    from source_inspection_document_profile import bounded_file
    paths = [manifest, boundary, profile_path]
    for seed in task.get('seed_files', []):
        digest = seed.get('content_blob_sha256')
        if digest is not None:
            if not isinstance(digest, str) or len(digest) != 64 or any(c not in '0123456789abcdef' for c in digest):
                raise ValueError('source_inspection_owner_blob_digest')
            blob = manifest.parent / 'blobs' / digest
            if _sha(bounded_file(blob, 8 * 1024 * 1024)) != digest:
                raise ValueError('source_inspection_owner_blob_identity')
            paths.append(blob)
    return list(dict.fromkeys(paths))


def command(profile, inputs, scratch, manifest, profile_path, profile_sha, boundary):
    """Read-only closed input mounts; no home, whole repo or host /proc mount."""
    python = Path(profile['python'])
    helper_directory = Path(__file__).resolve().parent
    tool = Path(profile['pdf_tool']['executable'])
    namespace = Path(profile['namespace_tool']['executable'])
    # Fixed interpreter base-prefix query executes no PDF/tool/task code.
    base = subprocess.run([str(python), '-I', '-c', 'import sys; print(sys.base_prefix)'],
                          capture_output=True, text=True, env={}, timeout=3, check=True).stdout.strip()
    readonly = [Path('/usr'), Path('/lib'), Path('/lib64'), Path('/bin'),
                python.parent.parent, python.resolve().parent.parent, Path(base)]
    readonly += [helper_directory / name for name in (
        'source_inspection_owner.py', 'source_inspection_evidence.py',
        'source_inspection_document_profile.py', 'source_inspection_documents.py',
        'source_representation.py', 'document_source_reproduction.py', 'fixture_blobs.py')]
    if python.is_symlink():
        target = Path(os.readlink(python))
        readonly.append((target if target.is_absolute() else python.parent / target).absolute().parent.parent)
    # Broad fixed system-library binds contain the approved /usr binary. A
    # separately approved non-system fixture executable gets a single-file bind.
    readonly += inputs + [tool]
    cmd = [str(namespace), '--die-with-parent', '--unshare-user', '--unshare-net',
           '--unshare-pid', '--cap-drop', 'ALL', '--clearenv', '--proc', '/proc',
           '--dev', '/dev', '--tmpfs', '/tmp']
    for path in dict.fromkeys(readonly):
        if path.exists():
            cmd += ['--ro-bind', str(path), str(path)]
    cmd += ['--bind', str(scratch), str(scratch), '--chdir', '/tmp', '--',
        str(python), '-I', str(helper_directory / 'source_inspection_owner.py'), '--inside',
        '--manifest', str(manifest), '--operator-profile', str(profile_path),
        '--operator-profile-sha256', profile_sha, '--boundary', str(boundary),
        '--output', str(scratch / 'verified.json')]
    return cmd


def inside(args):
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from source_inspection_evidence import main as reproduce
    first = args.output.with_name('first.json')
    second = args.output.with_name('second.json')
    common = ['--manifest', str(args.manifest), '--operator-profile', str(args.operator_profile),
              '--operator-profile-sha256', args.operator_profile_sha256, '--boundary', str(args.boundary)]
    reproduce(common + ['--output', str(first)])
    reproduce(common + ['--output', str(second)])
    if first.read_bytes() != second.read_bytes():
        raise ValueError('source_inspection_owner_independent_reproduction_mismatch')
    value = json.loads(first.read_bytes())
    _write(args.output, value)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('manifest', 'operator-profile', 'boundary', 'output'):
        parser.add_argument('--' + name, type=Path, required=True)
    parser.add_argument('--operator-profile-sha256', required=True)
    parser.add_argument('--inside', action='store_true')
    args = parser.parse_args(argv)
    if args.inside:
        inside(args)
        return 0
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    from source_inspection_document_profile import read_profile, validate_profile
    from source_inspection_evidence import PINNED_PYTHON
    from fixture_blobs import load_fixture_manifest
    started = time.monotonic()
    profile = read_profile(args.operator_profile, args.operator_profile_sha256)
    pins, _ = validate_profile(profile, manifest=args.manifest, boundary=args.boundary,
        helper=Path(__file__).with_name('source_inspection_evidence.py'), pinned_python=PINNED_PYTHON,
        validate_tool=False)
    if _sha(Path(sys.executable).read_bytes()) != profile['python_sha256']:
        raise ValueError('source_inspection_owner_interpreter')
    load_fixture_manifest(args.manifest)  # Validate complete sealed blob bounds before mounting.
    from source_inspection_document_profile import bounded_file
    raw_task = json.loads(bounded_file(args.manifest, MAX_MANIFEST))
    inputs = _mount_inputs(raw_task, args.manifest, args.boundary, args.operator_profile)
    evidence = args.output.parent / 'namespace-owner'
    evidence.mkdir(mode=0o700)
    scratch = evidence / 'scratch'
    scratch.mkdir(mode=0o700)
    cmd = command(profile, inputs, scratch, args.manifest, args.operator_profile,
                  args.operator_profile_sha256, args.boundary)
    remaining = COMPUTATION_SECONDS - (time.monotonic() - started)
    if remaining <= 0:
        raise ValueError('source_inspection_owner_setup_deadline')
    retired = run_namespace(cmd, evidence, computation_seconds=remaining)
    # Keep fixed declared total window descriptive, never mint a new compute grace.
    if retired['timed_out']:
        shutil.rmtree(scratch)
        raise ValueError('source_inspection_helper_timeout')
    if retired['returncode'] != 0:
        shutil.rmtree(scratch)
        raise ValueError('source_inspection_namespace_helper_failed')
    from source_inspection_document_profile import bounded_file
    value = json.loads(bounded_file(scratch / 'verified.json', 1024 * 1024))
    after, _ = validate_profile(profile, manifest=args.manifest, boundary=args.boundary,
        helper=Path(__file__).with_name('source_inspection_evidence.py'), pinned_python=PINNED_PYTHON,
        validate_tool=False)
    if after != pins or read_profile(args.operator_profile, args.operator_profile_sha256) != profile:
        raise ValueError('source_inspection_owner_pins_changed')
    value['namespace_retirement'] = dict(**retired, independent_reproductions=2,
        computation_limit_seconds=COMPUTATION_SECONDS)
    _write(args.output, value)
    shutil.rmtree(scratch)
    return 0


if __name__ == '__main__':
    sys.exit(main())
