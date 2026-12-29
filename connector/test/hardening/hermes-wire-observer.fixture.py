# SPDX-License-Identifier: MIT
"""Observe the socket coroutine without profiling startup or agent workers."""
from pathlib import Path
import runpy


def observe_wire(code, observer):
    observe_functions = runpy.run_path(str(Path(__file__).with_name('hermes-boundary-observer.fixture.py')))['observe_functions']
    return observe_functions([code], observer)
