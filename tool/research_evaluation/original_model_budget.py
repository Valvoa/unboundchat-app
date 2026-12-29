# SPDX-License-Identifier: MIT
"""One monotonic whole-run deadline for original main and compression calls."""
import math
import time


def positive_seconds(value, name):
    if type(value) not in (int, float) or not math.isfinite(value) or value <= 0:
        raise ValueError('Invalid original ' + name)
    return float(value)


class ModelBudget:
    def __init__(self, *, seconds=None, per_call_seconds=None, deadline=None):
        self.seconds = 1200.0 if seconds is None else positive_seconds(seconds, 'whole seconds')
        self.per_call_seconds = 180.0 if per_call_seconds is None else positive_seconds(per_call_seconds, 'per-call seconds')
        self.deadline = time.monotonic() + self.seconds if deadline is None else positive_seconds(deadline, 'absolute deadline')
    def remaining(self):
        return max(0.0, self.deadline - time.monotonic())
    def call_timeout(self):
        return min(self.per_call_seconds, self.remaining())
