# SPDX-License-Identifier: MIT
"""Stock Hermes relay adapter; deterministic engine at its public handler seam."""
import asyncio
import json
import os
from pathlib import Path
import sys
import traceback
import time

# Reuse the existing read-only-upstream / loopback-only audit policy.
import stock  # noqa: F401


async def run():
    from dotenv import load_dotenv
    from gateway.config import PlatformConfig
    from gateway.platform_registry import platform_registry
    from gateway.relay import register_relay_adapter
    from hermes_cli.config import get_env_path
    root = Path(sys.argv[1])
    for _ in range(400):
        if (root / 'enroll-ok').exists():
            break
        await asyncio.sleep(.1)
    if not (root / 'enroll-ok').exists():
        raise TimeoutError('stock_enrollment_unknown')
    load_dotenv(get_env_path(), override=True)
    assert register_relay_adapter()
    adapter = platform_registry.create_adapter('relay', PlatformConfig(enabled=True, extra={'text_batch_delay_seconds': 0, 'text_batch_split_delay_seconds': 0}))
    counts = {}
    entries = {}
    errors = []
    files = []

    def receipt():
        value = {'counts': counts, 'errors': errors, 'files': files, 'entries': entries}
        tmp = root / 'effects.new'
        tmp.write_text(json.dumps(value))
        tmp.replace(root / 'effects.json')

    async def handler(event):
        try:
            key = str(event.message_id)
            entered = time.time_ns() // 1_000_000
            counts[key] = counts.get(key, 0) + 1
            entries.setdefault(key, []).append(entered)
            receipt()  # Handler entry is observable before any reply work.
            assert counts[key] == 1
            metadata = {'thread_id': event.source.thread_id, 'user_id': event.source.user_id}
            if event.media_urls:
                import hashlib
                for url in event.media_urls:
                    data = Path(url).read_bytes()
                    files.append({'bytes': len(data), 'sha256': hashlib.sha256(data).hexdigest()})
                if event.text == 'echo-user-media':
                    import urllib.request
                    from urllib.parse import urlencode
                    query = urlencode({'message': str(event.message_id), 'conversation': event.source.thread_id})
                    def publish_inbound():
                        with urllib.request.urlopen(f'http://127.0.0.1:{os.environ["CROSS_STACK_CONTROL_PORT"]}/engine/echo-inbound?{query}') as response:
                            assert json.load(response)['published']
                    await asyncio.to_thread(publish_inbound)
                reply = await adapter.send(event.source.chat_id, 'file-received:' + key, metadata=metadata)
            elif event.text == 'agent-file':
                path = root / 'agent-file.txt'
                path.write_bytes(b'cross-stack-private-agent-file')
                reply = await adapter.send_document(event.source.chat_id, str(path), caption='agent-file-reply', file_name='agent.txt', metadata=metadata)
            elif event.text == 'long-stream':
                import urllib.request
                def stream_started():
                    with urllib.request.urlopen(f'http://127.0.0.1:{os.environ["CROSS_STACK_CONTROL_PORT"]}/engine/stream-started') as response:
                        assert json.load(response)['observed']
                await asyncio.to_thread(stream_started)
                reply = await adapter.send(event.source.chat_id, 'stream:0', metadata={**metadata, 'streaming': True})
                assert reply.success
                for index in range(130):
                    result = await adapter.edit_message(event.source.chat_id, reply.message_id, f'stream:{index + 1}', metadata={**metadata, 'streaming': True})
                    assert result.success
                reply = await adapter.edit_message(event.source.chat_id, reply.message_id, 'stream:complete', metadata=metadata)
            else:
                reply = await adapter.send(event.source.chat_id, 'echo:' + event.text, metadata=metadata)
            assert reply.success
            receipt()
        except Exception as error:
            errors.append({'errorType': type(error).__name__, 'code': 'scripted_engine_failed', 'locations': [f'{Path(f.filename).name}:{f.lineno}' for f in traceback.extract_tb(error.__traceback__)]})
            receipt()
            raise
    adapter.set_message_handler(handler)
    assert await adapter.connect()
    receipt()
    (root / 'stock-ready').write_text('ready')
    try:
        await asyncio.Event().wait()
    finally:
        await adapter.disconnect()


if __name__ == '__main__':
    try:
        asyncio.run(run())
    except Exception as error:
        diagnostic = {'errorType': type(error).__name__, 'code': 'stock_enrollment_unknown' if isinstance(error, TimeoutError) else 'stock_startup_failed',
                      'locations': [f'{Path(frame.filename).name}:{frame.lineno}' for frame in traceback.extract_tb(error.__traceback__)]}
        Path(sys.argv[1], 'stock-startup.json').write_text(json.dumps(diagnostic))
        sys.exit(1)
