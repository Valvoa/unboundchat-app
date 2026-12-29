# SPDX-License-Identifier: MIT
import concurrent.futures
import os
import socket
import subprocess
import sys
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch

import run as runner
from ports import PortAllocator, available, PortInUse


class PortAllocation(unittest.TestCase):
    def test_concurrent_fork_cannot_hold_another_worlds_reservation_at_preflight(self):
        # FD_CLOEXEC applies at exec, not fork. Hold a real fork before exec
        # while a second world hands off its relay reservation. Pipes/events
        # control the interleaving without sleeps or a probabilistic stress loop.
        ready_read, ready_write = os.pipe()
        release_read, release_write = os.pipe()
        handoff_attempted = threading.Event()
        lock = threading.Lock()
        original_spawn = subprocess.Popen

        class ObservedLock:
            def __enter__(self):
                if threading.current_thread().name == 'handoff':
                    handoff_attempted.set()
                lock.acquire()

            def __exit__(self, *args):
                lock.release()

        def before_exec():
            os.write(ready_write, b'x')
            os.read(release_read, 1)

        def spawn(command, **kwargs):
            if threading.current_thread().name == 'fork':
                kwargs['preexec_fn'] = before_exec
            return original_spawn(command, **kwargs)

        errors = []
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as temporary:
            worlds = []
            for _ in range(2):
                world = runner.World.__new__(runner.World)
                world.root, world.env = Path(temporary), os.environ.copy()
                world.children, world.logs, world.port_reservations = {}, [], {}
                worlds.append(world)
            reservation = runner.allocator.reserve()
            worlds[1].relay_port = reservation.getsockname()[1]
            worlds[1].port_reservations['relay_port'] = reservation

            def start(world, command):
                try:
                    world.start('relay', command)
                except BaseException as error:
                    errors.append(error)
                finally:
                    if threading.current_thread().name == 'handoff':
                        handoff_attempted.set()

            first = threading.Thread(name='fork', target=start,
                                     args=(worlds[0], [sys.executable, '-c', 'pass']))
            second = threading.Thread(name='handoff', target=start, args=(worlds[1], [
                sys.executable, '-c', 'import socket; s=socket.socket(); '
                f's.bind(("127.0.0.1", {worlds[1].relay_port})); s.listen()']))
            try:
                with patch.object(runner, 'spawn_lock', ObservedLock(), create=True), \
                        patch.object(runner.subprocess, 'Popen', side_effect=spawn):
                    first.start()
                    self.assertEqual(os.read(ready_read, 1), b'x')
                    second.start()
                    self.assertTrue(handoff_attempted.wait(5))
                    os.write(release_write, b'x')
                    first.join(5)
                    second.join(5)
                    self.assertFalse(first.is_alive() or second.is_alive())
                self.assertEqual(errors, [])
                for world in worlds:
                    self.assertEqual(world.children['relay'].wait(timeout=5), 0)
            finally:
                # Also unblock/reap the controlled fork when an assertion fails.
                os.write(release_write, b'x')
                first.join(5)
                if second.ident is not None:
                    second.join(5)
                for world in worlds:
                    world.close()
                for fd in (ready_read, ready_write, release_read, release_write):
                    os.close(fd)

    def test_outbound_connection_cannot_take_listener_during_handoff(self):
        # Force the source-port choice that automatic ephemeral allocation may
        # make during World.start's socket handoff; no machine sysctl changes.
        low, high = map(int, Path('/proc/sys/net/ipv4/ip_local_port_range').read_text().split())
        allocator = PortAllocator()
        self.addCleanup(allocator.close)
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as temporary, socket.socket() as peer:
            peer.bind(('127.0.0.1', 0))
            peer.listen()
            reservation = allocator.reserve()
            number = reservation.getsockname()[1]
            world = runner.World.__new__(runner.World)
            world.root, world.env = Path(temporary), os.environ.copy()
            world.children, world.logs = {}, []
            world.connector_port = number
            world.port_reservations = {'connector_port': reservation}
            with socket.socket() as client:
                def outbound_before_probe(port):
                    client.bind(('127.0.0.1', port if low <= port <= high else 0))
                    client.connect(peer.getsockname())
                    return available(port)

                try:
                    with patch.object(runner, 'available', side_effect=outbound_before_probe):
                        world.start('connector', [sys.executable, '-c',
                            'import socket; s=socket.socket(); s.bind(("127.0.0.1", ' + str(number) + '))'])
                    self.assertEqual(world.children['connector'].wait(timeout=5), 0)
                    self.assertNotEqual(client.getsockname()[1], number)
                finally:
                    world.close()

    def test_two_allocators_keep_host_claim_after_socket_handoff(self):
        # Both jobs scan exactly the same range, including after the first job
        # closes its TCP reservation but before its child has bound the port.
        first, second = PortAllocator(), PortAllocator()
        reservation = first.reserve()
        number = reservation.getsockname()[1]
        reservation.close()
        second.candidates = [number]
        second.cursor = 0
        try:
            with self.assertRaisesRegex(RuntimeError, 'dedicated_port_range_exhausted'):
                with second.reserve():
                    pass
            self.assertTrue(available(number))  # TCP is free; the host claim isn't.
            script = ('from ports import PortAllocator; '
                      f'a = PortAllocator(candidates=[{number}]); '
                      's = a.reserve(); s.close(); a.close()')
            command = [sys.executable, '-c', script]
            env = {**os.environ, 'PYTHONPATH': str(Path(__file__).parent.resolve())}
            other_job = subprocess.run(command, env=env, capture_output=True, timeout=5)
            self.assertNotEqual(other_job.returncode, 0)
            self.assertIn(b'dedicated_port_range_exhausted', other_job.stderr)
            first.close()
            other_job = subprocess.run(command, env=env, capture_output=True, timeout=5)
            self.assertEqual(other_job.returncode, 0, other_job.stderr)
        finally:
            first.close()
            second.close()

    def test_parallel_reservations_remain_owned_until_handoff(self):
        allocators = [PortAllocator() for _ in range(12)]
        for allocator in allocators:
            self.addCleanup(allocator.close)
            allocator.cursor = 0  # Force overlapping scans across world owners.
        with concurrent.futures.ThreadPoolExecutor(max_workers=12) as pool:
            sockets = list(pool.map(lambda index: allocators[index % 12].reserve(), range(120)))
        try:
            numbers = [listener.getsockname()[1] for listener in sockets]
            self.assertEqual(len(set(numbers)), 120)
            for number in numbers:
                self.assertFalse(available(number))
        finally:
            for listener in sockets:
                listener.close()
        self.assertTrue(all(available(number) for number in numbers))

    def test_configured_listener_ports_exclude_kernel_ephemeral_range(self):
        low, high = map(int, Path('/proc/sys/net/ipv4/ip_local_port_range').read_text().split())
        allocator = PortAllocator()
        self.addCleanup(allocator.close)
        with allocator.reserve() as listener:
            self.assertFalse(low <= listener.getsockname()[1] <= high)

    def test_probe_allows_an_owned_listener_restart_after_time_wait(self):
        number = runner.port()
        with socket.socket() as listener:
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            listener.bind(('127.0.0.1', number))
            listener.listen()
            self.assertFalse(available(number))
            with socket.create_connection(('127.0.0.1', number)) as client:
                connection, _ = listener.accept()
                connection.close()
                self.assertEqual(client.recv(1), b'')
        self.assertTrue(available(number))

    def test_every_external_listener_is_rechecked_before_child_start(self):
        for child, attributes in {'relay': ['relay_port', 'inspector_port'],
                                  'idp': ['idp_port'], 'witness': ['witness_port'],
                                  'connector': ['connector_port', 'control_port']}.items():
            for attribute in attributes:
                with self.subTest(child=child, port=attribute), socket.socket() as occupied:
                    number = runner.port()
                    occupied.bind(('127.0.0.1', number))
                    world = runner.World.__new__(runner.World)
                    setattr(world, attribute, number)
                    with patch.object(runner.subprocess, 'Popen') as spawn:
                        with self.assertRaises(PortInUse):
                            world.start(child, [])
                        spawn.assert_not_called()

    def test_collision_identifies_the_configured_endpoint_before_spawn(self):
        with socket.socket() as occupied:
            occupied.bind(('127.0.0.1', 0))
            world = runner.World.__new__(runner.World)
            world.inspector_port = occupied.getsockname()[1]
            with patch.object(runner.subprocess, 'Popen') as spawn:
                with self.assertRaises(PortInUse) as caught:
                    world.start('relay', [])
            self.assertEqual(caught.exception.endpoint, 'inspector_port')
            self.assertEqual(caught.exception.port, world.inspector_port)
            spawn.assert_not_called()

    def test_world_holds_all_endpoints_before_any_child_starts(self):
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as temporary:
            world = runner.World(Path(temporary))
            try:
                numbers = [getattr(world, attribute) for attribute in
                           ['relay_port', 'connector_port', 'control_port',
                            'witness_port', 'idp_port', 'inspector_port']]
                self.assertTrue(all(not available(number) for number in numbers))
            finally:
                world.close()
            self.assertTrue(all(available(number) for number in numbers))

    def test_close_releases_unstarted_world_reservations(self):
        world = runner.World.__new__(runner.World)
        allocator = PortAllocator()
        self.addCleanup(allocator.close)
        listener = allocator.reserve()
        number = listener.getsockname()[1]
        world.port_reservations = {'idp_port': listener}
        world.children, world.logs = {}, []
        self.assertFalse(available(number))
        world.close()
        self.assertTrue(available(number))


if __name__ == '__main__':
    unittest.main()
