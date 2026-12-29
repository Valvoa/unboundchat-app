# SPDX-License-Identifier: MIT
"""Passive, temporary evidence from the actual Linux dispatch interpreter.

The 100 ms observation window starts at dispatch, including source loading.
Only the detached publisher waits for that deadline or attempts summary I/O.
Daemon threads do not hold the command open. A syscall already in flight may
outlast the window. The observer never owns the sink, so a late result cannot
append or replace the publisher's one decision. Missing sink or bootstrap
failure can leave no receipt.

The Actions runner supplies the trusted summary file. The single append is
capped at 2048 bytes. No bus is opened. Local socket markers and effective-id
checks describe only existing paths.
"""
from _thread import start_new_thread
import os
import re
import stat
import sys
from threading import Event
import time


WALL_SECONDS = 0.100
BYTE_CAP = 2048
_PROC_LIMIT = 65536
_NAMESPACES = ("pid", "user", "mnt", "cgroup")
_CONTROLS = ("cgroup.type", "cgroup.controllers", "cgroup.subtree_control",
             "cgroup.events", "cgroup.procs", "cgroup.kill")
_STATES = ("unmeasured", "denied", "unavailable", "incomplete")
_ID = r"[0-9]{1,20}"
_TOKEN = r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}"
_GITHUB_CREDENTIAL = re.compile(r"gh[pousr]_|github_pat_", re.IGNORECASE)
_METADATA = {
    "GITHUB_JOB": _TOKEN,
    "GITHUB_RUN_ID": _ID,
    "GITHUB_RUN_ATTEMPT": _ID,
    "RUNNER_NAME": r"[A-Za-z0-9][A-Za-z0-9_. -]{0,63}",
}
_FIELDS = {
    "euid": _ID,
    **{f"ns_{name}": _ID for name in _NAMESPACES},
    "kernel_release": r"[0-9]{1,5}\.[0-9]{1,5}[A-Za-z0-9_.+-]{0,55}",
    "kernel_machine": r"[A-Za-z0-9_]{1,24}",
    "python_exe": rf"{_ID}\.{_ID}",  # Device and inode, without a path.
    "python_impl": r"[a-z][a-z0-9_]{0,19}",
    "python_version": r"[0-9]{1,5}(\.[0-9]{1,5}){2}",
    "python_isolated": "[01]",
    "python_ignore_environment": "[01]",
    "python_no_site": "[01]",
    "python_no_user_site": "[01]",
    "python_no_bytecode": "[01]",
    "python_safe_path": "[01]",
    "cgroup_v2_membership": "observed",
    "cgroup_v2_mount": "mapped",
    "cgroup_mount_mode": "read_only|read_write",
    "mount_traverse": "allowed",
    "member_traverse": "allowed",
    **{f"{control}_{mode}": "allowed"
       for control in _CONTROLS for mode in ("read", "write")},
    "user_bus_socket": "observed",
    "user_manager_socket": "observed",
    "system_manager_directory": "observed",
}
_UNMEASURED = (
    "binding_load", "bus_connection", "unix_fd_negotiation", "manager_identity",
    "manager_properties", "subscription", "connection_continuity",
)
_UNEXERCISED = ("create", "delegate", "place", "fresh_write", "signal", "custody")


def _capture(operation, *args):
    try:
        return operation(*args)
    except PermissionError:
        return "denied"
    except (FileNotFoundError, NotADirectoryError):
        return "unavailable"
    except OSError:
        return "incomplete"


def _proc_read(path):
    with open(path, "rb") as stream:
        value = stream.read(_PROC_LIMIT + 1)
    return value if len(value) <= _PROC_LIMIT and value.endswith(b"\n") else "incomplete"


def _namespace(name):
    target = os.readlink(f"/proc/self/ns/{name}")
    match = re.fullmatch(rf"{name}:\[({_ID})\]", target)
    return match[1] if match else "incomplete"


def _exe_identity():
    info = os.stat("/proc/self/exe")
    return f"{info.st_dev}.{info.st_ino}"


def _absolute_path(path):
    return (path.startswith(b"/") and b"\0" not in path and b"\n" not in path
            and (path == b"/" or all(part not in (b"", b".", b"..")
                                     for part in path[1:].split(b"/"))))


def _mount_path(raw):
    # mountinfo escapes only these four bytes. Decode in one pass.
    escapes = {b"040": b" ", b"011": b"\t", b"012": b"\n", b"134": b"\\"}
    return re.sub(rb"\\(040|011|012|134)", lambda match: escapes[match[1]], raw)


def _member_mount(mountinfo, member):
    mounts = {}
    candidates = []
    for line in mountinfo[:-1].split(b"\n"):
        before, separator, after = line.partition(b" - ")
        columns = before.split(b" ")
        filesystem = after.split(b" ")
        if not separator or len(columns) < 6 or len(filesystem) != 3:
            return "incomplete"
        mount_id, parent_id = columns[:2]
        if (not mount_id.isdigit() or not parent_id.isdigit() or mount_id in mounts
                or not re.fullmatch(rb"[0-9]+:[0-9]+", columns[2])
                or not all(columns) or not all(filesystem)):
            return "incomplete"
        root, mount = (_mount_path(value) for value in columns[3:5])
        if not _absolute_path(root) or not _absolute_path(mount):
            return "incomplete"
        mounts[mount_id] = (parent_id, mount)
        if filesystem[0] != b"cgroup2":
            continue
        if member == root or member.startswith(root.rstrip(b"/") + b"/"):
            relative = member[len(root):].lstrip(b"/")
            directory = mount.rstrip(b"/") + b"/" + relative if relative else mount
            candidates.append((mount_id, mount, directory))
    if len(candidates) != 1:
        return "incomplete" if candidates else "unavailable"

    mount_id, mount, directory = candidates[0]
    ancestors = {mount_id}
    current_id = mount_id
    while current_id in mounts:
        parent_id, current_mount = mounts[current_id]
        if parent_id == current_id and current_mount == b"/":
            break
        if parent_id in ancestors:
            return "incomplete"
        if parent_id in mounts:
            _, parent_mount = mounts[parent_id]
            if (current_mount != parent_mount
                    and not current_mount.startswith(parent_mount.rstrip(b"/") + b"/")):
                return "incomplete"
        ancestors.add(parent_id)
        current_id = parent_id

    controls = {directory.rstrip(b"/") + b"/" + name.encode("ascii") for name in _CONTROLS}
    for other_id, (_, other_mount) in mounts.items():
        if other_id == mount_id:
            continue
        if other_mount in controls or other_mount == mount:
            return "incomplete"
        # Only the selected mount's own parents may cover its route from above.
        if (directory == other_mount or directory.startswith(other_mount.rstrip(b"/") + b"/")):
            if other_id not in ancestors or not mount.startswith(other_mount.rstrip(b"/") + b"/"):
                return "incomplete"
    return mount, directory


def _kind(path, predicate):
    return "observed" if predicate(os.lstat(path).st_mode) else "incomplete"


def _access(path, mode):
    if os.access not in os.supports_effective_ids:
        return "unmeasured"
    try:
        return "allowed" if os.access(path, mode, effective_ids=True) else "denied"
    except NotImplementedError:
        return "unmeasured"


def _existing_access(check, path, predicate, modes):
    kind = check(_kind, path, predicate)
    return [check(_access, path, mode) if kind == "observed" else kind for mode in modes]


def _mount_mode(path):
    return "read_only" if os.statvfs(path).f_flag & os.ST_RDONLY else "read_write"


def _cgroup(check, fields):
    membership = check(_proc_read, "/proc/self/cgroup")
    if isinstance(membership, str):
        fields["cgroup_v2_membership"] = membership
        return
    members = [line[3:] for line in membership.split(b"\n") if line.startswith(b"0::")]
    if not members:
        fields["cgroup_v2_membership"] = "unavailable"
        return
    if len(members) != 1 or not _absolute_path(members[0]):
        fields["cgroup_v2_membership"] = "incomplete"
        return
    fields["cgroup_v2_membership"] = "observed"

    mountinfo = check(_proc_read, "/proc/self/mountinfo")
    mapping = _member_mount(mountinfo, members[0]) if isinstance(mountinfo, bytes) else mountinfo
    if isinstance(mapping, str):
        fields["cgroup_v2_mount"] = mapping
        return
    mount, directory = mapping
    fields["cgroup_v2_mount"] = "mapped"
    fields["cgroup_mount_mode"] = check(_mount_mode, mount)
    fields["mount_traverse"], = _existing_access(check, mount, stat.S_ISDIR, (os.X_OK,))
    fields["member_traverse"], = _existing_access(check, directory, stat.S_ISDIR, (os.X_OK,))
    for control in _CONTROLS:
        path = os.path.join(directory, control.encode("ascii"))
        fields[f"{control}_read"], fields[f"{control}_write"] = _existing_access(
            check, path, stat.S_ISREG, (os.R_OK, os.W_OK))


def _observe(deadline):
    def check(operation, *args):
        if time.monotonic() >= deadline:
            return "incomplete"
        return _capture(operation, *args)

    fields = {"euid": check(lambda: str(os.geteuid()))}
    for name in _NAMESPACES:
        fields[f"ns_{name}"] = check(_namespace, name)
    kernel = check(os.uname)
    fields["kernel_release"] = kernel if isinstance(kernel, str) else kernel.release
    fields["kernel_machine"] = kernel if isinstance(kernel, str) else kernel.machine
    fields["python_exe"] = check(_exe_identity)
    fields["python_impl"] = sys.implementation.name
    fields["python_version"] = ".".join(map(str, sys.version_info[:3]))
    for flag in ("isolated", "ignore_environment", "no_site", "no_user_site"):
        fields[f"python_{flag}"] = str(int(getattr(sys.flags, flag)))
    fields["python_no_bytecode"] = str(int(sys.dont_write_bytecode))
    if hasattr(sys.flags, "safe_path"):
        fields["python_safe_path"] = str(int(sys.flags.safe_path))
    _cgroup(check, fields)

    uid = fields["euid"]
    if re.fullmatch(_ID, uid):
        fields["user_bus_socket"] = check(_kind, f"/run/user/{uid}/bus", stat.S_ISSOCK)
        fields["user_manager_socket"] = check(
            _kind, f"/run/user/{uid}/systemd/private", stat.S_ISSOCK)
    fields["system_manager_directory"] = check(_kind, "/run/systemd/system", stat.S_ISDIR)
    return fields


def _validated(pattern, value):
    if (type(value) is str and len(value) <= 64 and re.fullmatch(pattern, value)
            and not _GITHUB_CREDENTIAL.search(value)):
        return value
    return "incomplete"


def _metadata_value(pattern, value):
    if value is None:
        return "unavailable"
    return _validated(pattern, value).replace(" ", "%20")


def _encode(site, identity, fields, reason):
    if site not in ("pg-suite", "hosted-dispatch"):
        raise ValueError("site")
    if reason not in ("none", "deadline", "observation", "encoding", "setup"):
        raise ValueError("reason")
    if len(identity) != len(_METADATA):
        raise ValueError("identity")
    metadata = {
        name: _metadata_value(pattern, value)
        for (name, pattern), value in zip(_METADATA.items(), identity)
    }
    observed = {
        name: value if type(value) is str and value in _STATES else _validated(pattern, value)
        for name, pattern in _FIELDS.items()
        for value in (fields.get(name, "unmeasured"),)
    }
    if reason == "none" and "incomplete" in (*metadata.values(), *observed.values()):
        reason = "partial"
    values = {
        "site": site,
        "sample": "observed" if reason == "none" else "incomplete",
        "reason": reason,
        **metadata,
        **observed,
        **dict.fromkeys(_UNMEASURED, "unmeasured"),
        **dict.fromkeys(_UNEXERCISED, "unexercised"),
    }
    line = " ".join(f"{name}={value}" for name, value in values.items())
    data = f"\n\n`native-ownership-receipt-v1 {line}`\n".encode("ascii")
    if len(data) > BYTE_CAP:
        raise ValueError("size")
    return data


def _append(summary, data):
    # The Actions runner already created this file. Never create or truncate it.
    if not stat.S_ISREG(os.lstat(summary).st_mode):
        return
    flags = os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC
    descriptor = os.open(summary, flags)
    try:
        if stat.S_ISREG(os.fstat(descriptor).st_mode):
            # One append, with no retry even if the filesystem reports a short write.
            if os.write(descriptor, data) != len(data):
                raise OSError("short summary append")
    finally:
        os.close(descriptor)


def publish(site, summary, identity, started):
    """Run only on the detached publisher, never on the command thread."""
    deadline = started + WALL_SECONDS
    try:
        fields, reason = _sample(deadline)
        try:
            data = _encode(site, identity, fields, reason)
        except Exception:
            data = _encode(site, (None,) * len(_METADATA), {}, "encoding")
        _append(summary, data)
    except BaseException:
        # An unusable sink or publisher has no second output channel.
        pass


def _sample(deadline):
    if time.monotonic() >= deadline:
        return {}, "deadline"
    outcome = None
    try:
        done = Event()

        def collect():
            nonlocal outcome
            try:
                try:
                    fields, reason = _observe(deadline), "none"
                except Exception:
                    fields, reason = {}, "observation"
                outcome = (time.monotonic(), fields, reason)
                done.set()
            except BaseException:
                # The publisher owns expiry even if the collector cannot report.
                pass

        start_new_thread(collect, ())
        done.wait(max(0, deadline - time.monotonic()))
    except Exception:
        return {}, "setup"
    result = outcome
    if result is None or result[0] >= deadline:
        return {}, "deadline"
    return result[1], result[2]
