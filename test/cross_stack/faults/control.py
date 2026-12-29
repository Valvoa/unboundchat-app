# SPDX-License-Identifier: MIT
"""Bounded JSON control channel shared by the original and fault scenarios."""
import json
from http.server import BaseHTTPRequestHandler


class ControlHandler(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'

    def log_message(self, *_args):
        return  # Request bodies and addresses never enter a log.

    def read_json(self):
        limit = 65536
        if self.headers.get('Transfer-Encoding') == 'chunked':
            chunks = bytearray()
            while True:
                count = int(self.rfile.readline(64).strip(), 16)
                if count == 0:
                    if self.rfile.readline(64) != b'\r\n':
                        raise ValueError('invalid_control_trailer')
                    break
                if count < 0 or len(chunks) + count > limit:
                    raise ValueError('control_limit')
                chunks.extend(self.rfile.read(count))
                if self.rfile.read(2) != b'\r\n':
                    raise ValueError('invalid_control_chunk')
            value = json.loads(chunks or b'{}')
        else:
            length = int(self.headers.get('Content-Length', '0'))
            if not 0 <= length <= limit:
                raise ValueError('control_limit')
            value = json.loads(self.rfile.read(length) or b'{}')
        if not isinstance(value, dict):
            raise ValueError('invalid_control_object')
        return value

    def json_response(self, status, value):
        data = json.dumps(value, separators=(',', ':')).encode()
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(data)))
        self.send_header('Connection', 'close')
        self.end_headers()
        self.wfile.write(data)
        self.close_connection = True
