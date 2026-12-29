# SPDX-License-Identifier: MIT
"""Acquire shared host admission before a standalone cross-stack run."""
import importlib.util
from pathlib import Path

_spec = importlib.util.spec_from_file_location(
    'host_admission', Path(__file__).resolve().parents[2] / 'tool/ci/host_admission.py')
_admission = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(_admission)


def wait():
    _admission.acquire('shared')


if __name__ == '__main__':
    wait()
