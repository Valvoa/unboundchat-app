# SPDX-License-Identifier: MIT
"""Observe selected stock functions without profiling unrelated Python work."""
import sys
import threading


def observe_functions(codes, observer, *, threads=False):
    codes = frozenset(codes)
    monitoring = getattr(sys, 'monitoring', None)
    if monitoring is None:
        previous = sys.getprofile()
        previous_thread = threading.getprofile()

        def profile(frame, event, value):
            if frame.f_code in codes:
                observer(frame, event, value)

        sys.setprofile(profile)
        if threads:
            # Install before the stock runtime creates its worker threads.
            threading.setprofile(profile)

        def close():
            sys.setprofile(previous)
            if threads:
                threading.setprofile(previous_thread)

        return close

    tool = monitoring.PROFILER_ID
    monitoring.use_tool_id(tool, 'hermes-kill-boundary')

    def started(_code, _offset):
        observer(sys._getframe(1), 'call', None)

    def returned(_code, _offset, value):
        observer(sys._getframe(1), 'return', value)

    monitoring.register_callback(tool, monitoring.events.PY_START, started)
    monitoring.register_callback(tool, monitoring.events.PY_RETURN, returned)
    for code in codes:
        monitoring.set_local_events(tool, code, monitoring.events.PY_START | monitoring.events.PY_RETURN)

    def close():
        for code in codes:
            monitoring.set_local_events(tool, code, 0)
        monitoring.register_callback(tool, monitoring.events.PY_START, None)
        monitoring.register_callback(tool, monitoring.events.PY_RETURN, None)
        monitoring.free_tool_id(tool)

    return close
