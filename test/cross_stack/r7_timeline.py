# SPDX-License-Identifier: MIT
"""Content-free cross-process observations on the supervisor's monotonic clock."""
import json
import re
import time


FIELDS = re.compile(r'\b(event|operation|operationId|side|phase|stage|state|reason|'
                    r'errorCode|durationMs|count|pollIntervalMs|waitingFor)='
                    r'([a-zA-Z0-9_.]+)(?=\s|$)')


class Timeline:
    def __init__(self, root):
        self.root, self.offsets, self.rows = root, {}, []

    def observe(self):
        for path in self.root.glob('*.log'):
            if path.name.startswith(('app-', 'connector', 'relay')):
                with path.open() as stream:
                    stream.seek(self.offsets.get(path.name, 0))
                    while True:
                        start_offset = stream.tell()
                        line = stream.readline()
                        if not line:
                            break
                        if not line.endswith('\n'):
                            stream.seek(start_offset)
                            break
                        fields = dict(FIELDS.findall(line.strip()))
                        if 'event' in fields:
                            if not fields['event'].startswith(('add_auto.', 'api.add_code.', 'api.hermes_')):
                                continue
                        else:
                            start, end = line.find('{'), line.rfind('}')
                            if start < 0 or end < start:
                                continue
                            try:
                                value = json.loads(line[start:end + 1])
                            except ValueError:
                                continue  # Partial/unrelated stdout is not an event.
                            code = value.get('code', '')
                            if not re.fullmatch(r'(?:add_auto[._]|r7_trace[.])[a-zA-Z0-9_.]+', code):
                                continue
                            fields = {'event': code}
                            for key in ('phase', 'operation', 'state', 'errorCode'):
                                v = value.get(key)
                                if isinstance(v, str) and re.fullmatch(r'[a-zA-Z0-9_.]+', v):
                                    fields[key] = v
                            for key in ('count', 'duration', 'ordinal'):
                                if isinstance(value.get(key), (int, float)):
                                    fields[key] = value[key]
                        self.rows.append({'source': path.stem, 'observed': time.monotonic(), **fields})
                    self.offsets[path.name] = stream.tell()

    def receipt(self, submitted):
        self.observe()
        return [{'ms': round((r['observed'] - submitted) * 1000),
                 **{k: v for k, v in r.items() if k != 'observed'}}
                for r in self.rows if r['observed'] >= submitted]
