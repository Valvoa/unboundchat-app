# SPDX-License-Identifier: MIT
"""Host-owned loopback ports outside the kernel ephemeral client range.

Servers supporting port zero should bind it directly and publish getsockname().
External CLIs requiring a port keep a reservation until immediately before spawn;
a separate kernel claim survives that handoff across concurrent jobs/worktrees.
The hosted ownership/readiness check still detects unrelated listeners.
"""
import atexit
import errno
from pathlib import Path
import secrets
import socket
import threading


class PortInUse(RuntimeError):
    def __init__(self, child, world=None, *, endpoint=None, port=None):
        super().__init__('startup_address_in_use')
        self.child = child
        self.world = world
        self.endpoint = endpoint
        self.port = port


def available(port):
    with socket.socket() as listener:
        listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            listener.bind(('127.0.0.1', port))
        except OSError as error:
            if error.errno == errno.EADDRINUSE:
                return False
            raise
    return True


class PortAllocator:
    def __init__(self, ephemeral=None, candidates=None):
        if ephemeral is None:
            try:
                ephemeral = tuple(map(int, Path('/proc/sys/net/ipv4/ip_local_port_range').read_text().split()))
            except FileNotFoundError:
                ephemeral = (32768, 60999)
        low, high = ephemeral
        self.candidates = [number for number in (range(20000, 32000) if candidates is None else candidates)
                           if not low <= number <= high]
        self.cursor = secrets.randbelow(len(self.candidates)) if self.candidates else 0
        self.used = set()
        self.claims = []
        self.lock = threading.Lock()

    def reserve(self):
        with self.lock:
            for _ in self.candidates:
                number = self.candidates[self.cursor]
                self.cursor = (self.cursor + 1) % len(self.candidates)
                if number in self.used:
                    continue
                # Linux abstract sockets are host/network-namespace scoped,
                # independent of checkout paths, and released on process exit.
                # Keep this claim after TCP handoff and through every retry so
                # another allocator cannot choose the same unbound endpoint.
                claim = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
                listener = socket.socket()
                try:
                    claim.bind('\0unboundchat.cross-stack.tcp.127.0.0.1:' + str(number))
                    listener.bind(('127.0.0.1', number))
                except OSError as error:
                    listener.close()
                    claim.close()
                    if error.errno == errno.EADDRINUSE:
                        continue
                    raise
                except BaseException:
                    listener.close()
                    claim.close()
                    raise
                self.used.add(number)
                self.claims.append(claim)
                return listener
        raise RuntimeError('dedicated_port_range_exhausted')

    def close(self):
        # The owner must have stopped all children before releasing claims.
        with self.lock:
            for claim in self.claims:
                claim.close()
            self.claims.clear()

    def allocate(self):
        # Compatibility for callers that cannot retain a socket. Hosted World
        # uses reserve() instead; direct-bind fixtures publish their own ports.
        with self.reserve() as listener:
            return listener.getsockname()[1]


allocator = PortAllocator()
atexit.register(allocator.close)


def port():
    return allocator.allocate()
